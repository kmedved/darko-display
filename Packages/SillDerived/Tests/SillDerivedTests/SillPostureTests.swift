// SPDX-License-Identifier: Apache-2.0
// The values checked here are Sill's measurements of the iPhone Duo on the iOS 27.1 simulator
// (Sill's iOSClient/DuoPosture.swift at 16a7d44, Copyright 2026 Noah Saffer).

import CoreGraphics
import SillPosture
import Testing

/// The Duo's displays as Sill measured them.
private enum Duo {
    static let innerUpright = CGSize(width: 669, height: 951)
    static let innerSideways = CGSize(width: 951, height: 669)
    static let coverUpright = CGSize(width: 466, height: 678)
    static let coverSideways = CGSize(width: 678, height: 466)
    /// The `.division` region: 40 pt, 20 each side of the crease at 475.5.
    static let bookBand = CGRect(x: 455.5, y: 0, width: 40, height: 669)
    static let laptopBand = CGRect(x: 0, y: 455.5, width: 669, height: 40)
}

@Suite("Poses")
struct DuoPoseTests {
    @Test("each hinge and orientation is one of the six poses", arguments: [
        (DuoPosture.Hinge.closed, Duo.coverUpright, DuoPosture.Pose.closedUpright),
        (.closed, Duo.coverSideways, .closedSide),
        (.partiallyOpen, Duo.innerUpright, .laptop),
        (.partiallyOpen, Duo.innerSideways, .book),
        (.fullyOpen, Duo.innerUpright, .flatPortrait),
        (.fullyOpen, Duo.innerSideways, .flatLandscape),
        (.unknown, Duo.innerUpright, .unknown),
        (.unknown, Duo.innerSideways, .unknown),
    ])
    func classification(hinge: DuoPosture.Hinge, size: CGSize, pose: DuoPosture.Pose) {
        #expect(DuoPosture(hinge: hinge, fold: nil).pose(size) == pose)
    }

    @Test("the fold is in the way only half-folded")
    func band() {
        #expect(DuoPosture.unknown.band(in: Duo.innerSideways) == nil)

        let book = DuoPosture(hinge: .partiallyOpen, fold: Duo.bookBand)
        #expect(book.band(in: Duo.innerSideways) == Duo.bookBand)
        #expect(DuoPosture(hinge: .partiallyOpen, fold: Duo.laptopBand).band(in: Duo.innerUpright) == Duo.laptopBand)

        // Clipped to the screen; off it entirely, no band.
        #expect(book.band(in: CGSize(width: 475.5, height: 669)) == CGRect(x: 455.5, y: 0, width: 20, height: 669))
        #expect(book.band(in: CGSize(width: 400, height: 669)) == nil)

        #expect(DuoPosture(hinge: .fullyOpen, fold: Duo.bookBand).band(in: Duo.innerSideways) == nil)
        #expect(DuoPosture(hinge: .closed, fold: nil).band(in: Duo.coverUpright) == nil)
    }

    @Test("before the hinge's first report the fold says which display and pose")
    func hingeBeforeReport() {
        #expect(DuoPosture.hinge(reported: .unknown, regionActive: true) == .partiallyOpen)
        #expect(DuoPosture.hinge(reported: .unknown, regionActive: false) == .fullyOpen)
        #expect(DuoPosture.hinge(reported: .unknown, regionActive: nil) == .unknown)
        #expect(DuoPosture.hinge(reported: .closed, regionActive: true) == .closed)
    }
}

@Suite("Harness stand-in")
struct HarnessStandInTests {
    @Test("the poses, their fold and safe area", arguments: [
        ("669x951", "half", DuoPosture.Hinge.partiallyOpen, Duo.laptopBand as CGRect?),
        ("951X669", "HALF", .partiallyOpen, Duo.bookBand),
        ("951x669", "flat", .fullyOpen, Duo.bookBand),
        ("466x678", "closed", .closed, nil),
    ])
    func poses(layout: String, argument: String, hinge: DuoPosture.Hinge, fold: CGRect?) throws {
        let standIn = try #require(DuoPosture.HarnessStandIn(layout: layout, hinge: argument))
        #expect(standIn.hinge == hinge)
        #expect(standIn.fold == fold)
    }

    @Test("each display's safe area: the status bar hidden while the hinge is open")
    func insets() throws {
        func insets(_ layout: String, _ hinge: String?) throws -> (CGFloat, CGFloat, CGFloat, CGFloat) {
            try #require(DuoPosture.HarnessStandIn(layout: layout, hinge: hinge)?.insets)
        }
        #expect(try insets("951x669", nil) == (0, 0, 34, 84))
        #expect(try insets("951x669", "half") == (0, 0, 34, 0))
        #expect(try insets("669x951", nil) == (82, 0, 34, 0))
        #expect(try insets("669x951", "flat") == (0, 0, 34, 0))
        // The cover keeps its camera's strip.
        #expect(try insets("466x678", "closed") == (0, 0, 34, 84))
        #expect(try insets("678x466", "closed") == (0, 84, 34, 0))
    }

    @Test("without a known -DarkoHinge the harness knows no hinge", arguments: [nil, "open", "", "partiallyOpen", "1"])
    func withoutHinge(argument: String?) throws {
        let standIn = try #require(DuoPosture.HarnessStandIn(layout: "951x669", hinge: argument))
        #expect(standIn.size == Duo.innerSideways)
        #expect(standIn.hinge == nil)
        #expect(standIn.fold == nil)
    }

    @Test("an odd size has no safe area")
    func oddSize() throws {
        let standIn = try #require(DuoPosture.HarnessStandIn(layout: "1000x710", hinge: "half"))
        #expect(standIn.size == CGSize(width: 1000, height: 710))
        #expect(standIn.fold == CGRect(x: 480, y: 0, width: 40, height: 710))
        #expect(standIn.insets == nil)
    }

    @Test("no stand-in without a valid -DarkoLayout", arguments: [nil, "", "abc", "0x951", "669x-951", "669x951x2", "669x"])
    func invalid(layout: String?) {
        #expect(DuoPosture.HarnessStandIn(layout: layout, hinge: "half") == nil)
        #expect(DuoPosture.HarnessStandIn.launched == nil)     // swift test passes no -DarkoLayout
    }
}
