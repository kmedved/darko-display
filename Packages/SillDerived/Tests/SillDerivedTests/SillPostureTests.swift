// SPDX-License-Identifier: Apache-2.0
// The values checked here are Sill's measurements of the iPhone Duo on the iOS 27.1 simulator
// (Sill's iOSClient/DuoPosture.swift at 16a7d44, Copyright 2026 Noah Saffer).

import CoreGraphics
import Foundation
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

@Suite("Duo dimensions")
struct DuoDimensionTests {
    @Test("the inner display's fold is 40 pt at 455.5–495.5 down the longer side")
    func innerFold() {
        let sideways = DuoPosture.standInFold(Duo.innerSideways)
        #expect(sideways == Duo.bookBand)
        #expect(sideways.minX == 455.5 && sideways.maxX == 495.5 && sideways.midX == 475.5)

        let upright = DuoPosture.standInFold(Duo.innerUpright)
        #expect(upright == Duo.laptopBand)
        #expect(upright.minY == 455.5 && upright.maxY == 495.5 && upright.midY == 475.5)
    }

    @Test("each display's safe area, with and without the status bar")
    func displayInsets() throws {
        let sideways = try #require(DuoPosture.displayInsets(Duo.innerSideways))
        #expect(sideways == (0, 0, 34, 84))
        let sidewaysHidden = try #require(DuoPosture.displayInsets(Duo.innerSideways, statusBarHidden: true))
        #expect(sidewaysHidden == (0, 0, 34, 0))

        let upright = try #require(DuoPosture.displayInsets(Duo.innerUpright))
        #expect(upright == (82, 0, 34, 0))
        let uprightHidden = try #require(DuoPosture.displayInsets(Duo.innerUpright, statusBarHidden: true))
        #expect(uprightHidden == (0, 0, 34, 0))

        // The cover keeps its camera strip either way.
        let cover = try #require(DuoPosture.displayInsets(Duo.coverUpright))
        #expect(cover == (0, 0, 34, 84))
        let coverHidden = try #require(DuoPosture.displayInsets(Duo.coverUpright, statusBarHidden: true))
        #expect(coverHidden == (0, 0, 34, 84))
        let coverSide = try #require(DuoPosture.displayInsets(Duo.coverSideways))
        #expect(coverSide == (0, 84, 34, 0))

        #expect(DuoPosture.displayInsets(CGSize(width: 393, height: 852)) == nil)
    }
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

    @Test("poses keep duorig's names")
    func rawValues() {
        #expect(DuoPosture.Pose.closedUpright.rawValue == "closed-upright")
        #expect(DuoPosture.Pose.closedSide.rawValue == "closed-side")
        #expect(DuoPosture.Pose.flatPortrait.rawValue == "flat-portrait")
        #expect(DuoPosture.Pose.flatLandscape.rawValue == "flat-landscape")
        #expect(DuoPosture.Pose.book.rawValue == "book")
        #expect(DuoPosture.Pose.laptop.rawValue == "laptop")
    }

    @Test("the fold is in the way only half-folded")
    func foldInfo() {
        #expect(DuoPosture.unknown.info(in: Duo.innerSideways) == .inferred)

        let book = DuoPosture(hinge: .partiallyOpen, fold: Duo.bookBand)
        #expect(book.foldActive)
        #expect(book.info(in: Duo.innerSideways) == .known(Duo.bookBand))
        #expect(book.info(in: Duo.innerSideways).verticalBand == Duo.bookBand)
        #expect(book.info(in: Duo.innerSideways).horizontalBand == nil)

        let laptop = DuoPosture(hinge: .partiallyOpen, fold: Duo.laptopBand)
        #expect(laptop.info(in: Duo.innerUpright).horizontalBand == Duo.laptopBand)
        #expect(laptop.info(in: Duo.innerUpright).verticalBand == nil)

        // Clipped to the screen; off it entirely, no band.
        #expect(book.info(in: CGSize(width: 475.5, height: 669)) == .known(CGRect(x: 455.5, y: 0, width: 20, height: 669)))
        #expect(book.info(in: CGSize(width: 400, height: 669)) == .known(nil))

        let flat = DuoPosture(hinge: .fullyOpen, fold: Duo.bookBand)
        #expect(!flat.foldActive)
        #expect(flat.info(in: Duo.innerSideways) == .known(nil))

        let cover = DuoPosture(hinge: .closed, fold: nil)
        #expect(cover.info(in: Duo.coverUpright) == .known(nil))
        #expect(!cover.onInnerDisplay)
        #expect(book.onInnerDisplay && flat.onInnerDisplay)
    }

    @Test("before the hinge's first report the fold says which display and pose")
    func hingeBeforeReport() {
        #expect(DuoPosture.hinge(reported: .unknown, regionActive: true) == .partiallyOpen)
        #expect(DuoPosture.hinge(reported: .unknown, regionActive: false) == .fullyOpen)
        #expect(DuoPosture.hinge(reported: .unknown, regionActive: nil) == .unknown)
        #expect(DuoPosture.hinge(reported: .closed, regionActive: true) == .closed)
    }

    @Test("the stream screen hides the status bar on the inner display in every pose", arguments: [
        (DuoPosture.Pose.laptop, true), (.flatPortrait, true), (.book, true), (.flatLandscape, true),
        (.closedUpright, false), (.closedSide, false), (.unknown, false),
    ])
    func hidesStatusBar(pose: DuoPosture.Pose, hidden: Bool) {
        #expect(DuoPosture.hidesStatusBar(pose) == hidden)
    }

    @Test("the console line")
    func describe() {
        #expect(DuoPosture(hinge: .partiallyOpen, fold: Duo.bookBand).describe(Duo.innerSideways)
                == "book, the fold x 455.5–495.5 in the way, 951×669")
        #expect(DuoPosture(hinge: .fullyOpen, fold: Duo.laptopBand).describe(Duo.innerUpright)
                == "flat-portrait, the fold y 455.5–495.5 flat, 669×951")
        #expect(DuoPosture(hinge: .closed, fold: nil).describe(Duo.coverUpright) == "closed-upright, 466×678")
    }
}

@Suite("Portrait split")
struct PortraitSplitTests {
    @Test("inferred: the middle, in whole points")
    func inferred() {
        let split = DuoPosture.portraitSplit(Duo.innerUpright, .inferred, aspect: 1.6, controls: 200)
        #expect(split == DuoPosture.PortraitSplit(picture: 476, controls: 476))
    }

    @Test("the laptop pose: the picture above the fold, the controls below it, never into it")
    func laptop() {
        let fold = DuoPosture(hinge: .partiallyOpen, fold: Duo.laptopBand).info(in: Duo.innerUpright)
        let split = DuoPosture.portraitSplit(Duo.innerUpright, fold, aspect: 1.6, controls: 200)
        #expect(split == DuoPosture.PortraitSplit(picture: 455, controls: 496))
    }

    @Test("open flat: the picture's shape, between the least pane and the least trackpad")
    func flat() {
        let fold = DuoPosture(hinge: .fullyOpen, fold: Duo.laptopBand).info(in: Duo.innerUpright)
        // 653 pt of picture at 16:10 is 408 tall, plus 8 above and below.
        #expect(DuoPosture.portraitSplit(Duo.innerUpright, fold, aspect: 1.6, controls: 200)
                == DuoPosture.PortraitSplit(picture: 424, controls: 424))
        // A tall picture stops where it leaves the controls and a 200 pt trackpad.
        #expect(DuoPosture.portraitSplit(Duo.innerUpright, fold, aspect: 0.5, controls: 200)
                == DuoPosture.PortraitSplit(picture: 551, controls: 551))
        // A wide one never goes under 160.
        #expect(DuoPosture.portraitSplit(Duo.innerUpright, fold, aspect: 10, controls: 200)
                == DuoPosture.PortraitSplit(picture: 160, controls: 160))
    }

    @Test("the crease and the room above it")
    func crease() throws {
        let laptop = DuoPosture(hinge: .partiallyOpen, fold: Duo.laptopBand).info(in: Duo.innerUpright)
        let known = try #require(DuoPosture.crease(Duo.innerUpright, laptop))
        #expect(known == (455.5, 495.5))
        #expect(DuoPosture.roomAboveFold(Duo.innerUpright, laptop) == 455.5)

        let inferred = try #require(DuoPosture.crease(CGSize(width: 710, height: 1000), .inferred))
        #expect(inferred == (500, 500))
        #expect(DuoPosture.roomAboveFold(CGSize(width: 710, height: 1000), .inferred) == nil)
        #expect(DuoPosture.crease(Duo.innerSideways, .inferred) == nil)
    }

    @Test("the pane's shape open flat")
    func paneAspect() {
        #expect(DuoPosture.paneAspect(video: CGSize(width: 2000, height: 1000), fitsWindowToPane: false) == 2)
        #expect(DuoPosture.paneAspect(video: CGSize(width: 2000, height: 1000), fitsWindowToPane: true) == 1.6)
        #expect(DuoPosture.paneAspect(video: .zero, fitsWindowToPane: false) == 1.6)
    }
}

@Suite("Harness stand-in")
struct HarnessStandInTests {
    @Test("-DarkoLayout and -DarkoHinge from the process's arguments")
    func parsesArguments() throws {
        let standIn = try #require(DuoPosture.HarnessStandIn(arguments: [
            "/path/to/App", "--host", "127.0.0.1", "-DarkoLayout", "669x951", "-DarkoHinge", "half",
        ]))
        #expect(standIn.size == Duo.innerUpright)
        #expect(standIn.hinge == .partiallyOpen)
        #expect(standIn.fold == Duo.laptopBand)
        #expect(standIn.posture.pose(standIn.size) == .laptop)
        #expect(standIn.posture.info(in: standIn.size) == .known(Duo.laptopBand))
        let insets = try #require(standIn.insets(streamScreen: true))
        #expect(insets == (0, 0, 34, 0))
        let connect = try #require(standIn.insets(streamScreen: false))
        #expect(connect == (82, 0, 34, 0))
    }

    @Test("each hinge argument", arguments: [
        ("closed", DuoPosture.Hinge.closed), ("half", .partiallyOpen), ("flat", .fullyOpen),
        ("HALF", .partiallyOpen), ("Flat", .fullyOpen),
    ])
    func hingeArgument(argument: String, hinge: DuoPosture.Hinge) {
        #expect(DuoPosture.hinge(argument: argument) == hinge)
    }

    @Test("anything else is no hinge", arguments: ["open", "", "partiallyOpen", "1"])
    func noHinge(argument: String) {
        #expect(DuoPosture.hinge(argument: argument) == nil)
    }

    @Test("the book pose, the flat poses and the cover")
    func poses() throws {
        let book = try #require(DuoPosture.HarnessStandIn(layout: "951X669", hinge: "half"))
        #expect(book.fold == Duo.bookBand)
        #expect(book.posture.pose(book.size) == .book)
        #expect(book.posture.foldActive)

        let flat = try #require(DuoPosture.HarnessStandIn(layout: "951x669", hinge: "flat"))
        #expect(flat.fold == Duo.bookBand)
        #expect(flat.posture.pose(flat.size) == .flatLandscape)
        #expect(flat.posture.info(in: flat.size) == .known(nil))

        let cover = try #require(DuoPosture.HarnessStandIn(arguments: ["-DarkoLayout", "466x678", "-DarkoHinge", "closed"]))
        #expect(cover.fold == nil)
        #expect(cover.posture == DuoPosture(hinge: .closed, fold: nil))
        #expect(cover.posture.pose(cover.size) == .closedUpright)
        let coverInsets = try #require(cover.insets(streamScreen: true))
        #expect(coverInsets == (0, 0, 34, 84))
    }

    @Test("without -DarkoHinge the harness knows no hinge")
    func withoutHinge() throws {
        let standIn = try #require(DuoPosture.HarnessStandIn(arguments: ["-DarkoLayout", "951x669"]))
        #expect(standIn.hinge == nil)
        #expect(standIn.fold == nil)
        #expect(standIn.posture == .unknown)
        #expect(standIn.posture.info(in: standIn.size) == .inferred)
        let insets = try #require(standIn.insets(streamScreen: true))
        #expect(insets == (0, 0, 34, 84))     // the status bar shows: no pose hides it

        let unknownHinge = try #require(DuoPosture.HarnessStandIn(arguments: ["-DarkoLayout", "951x669", "-DarkoHinge", "open"]))
        #expect(unknownHinge.hinge == nil)
    }

    @Test("an odd size has no safe area")
    func oddSize() throws {
        let standIn = try #require(DuoPosture.HarnessStandIn(layout: "1000x710", hinge: "half"))
        #expect(standIn.size == CGSize(width: 1000, height: 710))
        #expect(standIn.fold == CGRect(x: 480, y: 0, width: 40, height: 710))
        #expect(standIn.insets(streamScreen: true) == nil)
    }

    @Test("no stand-in without a valid -DarkoLayout", arguments: [
        [String](),
        ["-DarkoHinge", "half"],
        ["-DarkoLayout"],
        ["-DarkoLayout", "abc"],
        ["-DarkoLayout", "0x951"],
        ["-DarkoLayout", "669x-951"],
        ["-DarkoLayout", "669x951x2"],
        ["-DarkoLayout", "669x"],
        ["-SillLayout", "669x951", "-SillHinge", "half"],
    ])
    func invalid(arguments: [String]) {
        #expect(DuoPosture.HarnessStandIn(arguments: arguments) == nil)
    }

    @Test("the last of a repeated flag wins")
    func lastWins() throws {
        let standIn = try #require(DuoPosture.HarnessStandIn(arguments: [
            "-DarkoLayout", "669x951", "-DarkoHinge", "half", "-DarkoLayout", "951x669",
        ]))
        #expect(standIn.size == Duo.innerSideways)
        #expect(standIn.posture.pose(standIn.size) == .book)
    }

    @Test("the flags, keys and named space")
    func names() {
        #expect(DuoPosture.HarnessStandIn.layoutFlag == "-DarkoLayout")
        #expect(DuoPosture.HarnessStandIn.hingeFlag == "-DarkoHinge")
        #expect(DuoPosture.HarnessStandIn.layoutKey == "DarkoLayout")
        #expect(DuoPosture.HarnessStandIn.hingeKey == "DarkoHinge")
        #expect(DuoPosture.displaySpace == "darko.display")
        #expect(DuoPosture.HarnessStandIn.launched == nil)     // swift test passes no -DarkoLayout
    }
}
