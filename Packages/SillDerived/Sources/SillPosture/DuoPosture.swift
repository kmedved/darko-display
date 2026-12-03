// Derived from Sill (github.com/Saffsanity/sill) iOSClient/DuoPosture.swift at 16a7d44. Copyright 2026 Noah Saffer. Licensed under the Apache License 2.0. Modified by darko-display: made every type and rule public with explicit Sendable conformances and public memberwise initializers (layout logic unchanged); the harness stand-in reads -DarkoLayout/-DarkoHinge instead of -SillLayout/-SillHinge, its named space is "darko.display", and it gains DuoPosture.HarnessStandIn (the launch-argument parsing and fake-display posture, adapted from iOSClient/ContentView.swift's LayoutHarness.Spec).
// SPDX-License-Identifier: Apache-2.0

public import Foundation
import CoreGraphics

// The iPhone Duo's posture, and the layout rules that follow from it (Sill's docs/iphone-duo-plan.md).
//
// In darko-display: the SillPosture library, so DarkoKit and the apps share one set of rules. Comments
// that name Sill's views (StreamScreen, PortraitStreamScreen, ContentView, KeyboardFrameMonitor, …)
// describe where Sill applies each rule and why; the rules themselves are unchanged.
//
// Pure: Foundation and CoreGraphics only, so it builds and is tested on the Mac too. Its
// inputs come from DuoPostureReader.swift, which reads iOS 27.1's hinge (`onHingeChange`) and the
// fold's reserved region (`GeometryProxy.reservedRegions(kind: .division)`). Before iOS 27.1, and on
// any device without a hinge (every iPhone and iPad until the Duo), nothing is known and every rule
// here answers exactly as the size alone did before (`FoldInfo.inferred`).
//
// What the device reports, measured on the iOS 27.1 simulator (the plan's Facts): one window scene
// that moves between the displays as the hinge closes and opens; on the inner display (951×669 pt
// sideways, 669×951 upright) a `.division` region 40 pt wide down the middle of its longer side (the
// crease at 475.5, with 20 pt of margin each side), active exactly while the hinge is partly open
// (the book and laptop poses) and inactive open flat; on the cover (466×678, 678×466) none.

/// What a layout knows of a fold across it.
public enum FoldInfo: Equatable, Sendable {
    /// Nothing known (before iOS 27.1, a device without a hinge): the rules infer the half-folded
    /// Duo's crease from the screen's size alone, exactly as before.
    case inferred
    /// The device said: the band nothing interactive sits on while the display is half-folded (the
    /// fold's reserved region, margins included, in the layout's own space and clipped to it), or
    /// nil when nothing is folded across this screen (open flat, the cover).
    case known(CGRect?)

    /// The band, when the device said there is one.
    public var band: CGRect? {
        if case .known(let band) = self { return band }
        return nil
    }

    /// A fold down the middle of a screen held sideways: the book pose.
    public var verticalBand: CGRect? {
        guard let band, band.height > band.width else { return nil }
        return band
    }

    /// A fold across a screen held upright: the laptop pose.
    public var horizontalBand: CGRect? {
        guard let band, band.width >= band.height else { return nil }
        return band
    }
}

/// The posture as one screen of Sill sees it: the hinge, and the fold in that screen's own space.
public struct DuoPosture: Equatable, Sendable {
    /// The hinge as iOS 27.1 reports it (`DeviceHinge.Status`); `unknown` before iOS 27.1 and on a
    /// device without one.
    public enum Hinge: String, Equatable, Sendable {
        case unknown, closed, partiallyOpen, fullyOpen
    }

    /// The six poses, in duorig's words (Tests/duorig); `unknown` when nothing is known.
    public enum Pose: String, Equatable, Sendable {
        case unknown
        case book
        case laptop
        case flatLandscape = "flat-landscape"
        case flatPortrait = "flat-portrait"
        case closedUpright = "closed-upright"
        case closedSide = "closed-side"
    }

    public var hinge: Hinge = .unknown
    /// The display's fold (its `.division` reserved region, margins included) in the screen's own
    /// space, in the way or not; nil on a display without one (the cover).
    public var fold: CGRect? = nil

    public init(hinge: Hinge = .unknown, fold: CGRect? = nil) {
        self.hinge = hinge
        self.fold = fold
    }

    public static let unknown = DuoPosture()

    /// The fold is in the way exactly while the hinge is partly open: iOS reports the region active
    /// then and only then (90° and 174° alike), and the hinge's change is what redraws the layouts.
    public var foldActive: Bool { hinge == .partiallyOpen && fold != nil }

    /// What the layout rules get for a screen of `size`.
    public func info(in size: CGSize) -> FoldInfo {
        guard hinge != .unknown else { return .inferred }
        guard foldActive, let fold else { return .known(nil) }
        let band = fold.intersection(CGRect(origin: .zero, size: size))
        return .known(band.isNull || band.isEmpty ? nil : band)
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

    /// The hinge open: Sill is on the inner display (the book, laptop and open flat poses).
    public var onInnerDisplay: Bool { hinge == .partiallyOpen || hinge == .fullyOpen }

    /// The hinge to go by: what `onHingeChange` reported, or, before its first call (a frame or two
    /// after launch on a device, longer in the simulator), what the display's fold says where it has
    /// one (only the inner display does): in the way, half-folded; not, open flat. Neither: unknown,
    /// as on every device without a hinge, where no display has a fold.
    public static func hinge(reported: Hinge, regionActive: Bool?) -> Hinge {
        guard reported == .unknown, let regionActive else { return reported }
        return regionActive ? .partiallyOpen : .fullyOpen
    }

    /// Whether the stream screen hides the status bar: on the inner display in every pose (Noah,
    /// 2026-10-09: option 1 of the three the mock canvas drew side by side). Upright (the laptop
    /// pose, open flat upright) it would take 82 pt at the top out of the picture above the fold;
    /// sideways (the book pose, open flat sideways) an 84 pt strip at the side out of the picture's
    /// width, so Sill has all 951 pt and the book pose's bar keeps its regular size (`bookBar`). It
    /// stays on the cover, as on an iPhone, and on every other screen in every pose (the connect
    /// screen keeps the clock and the Wi-Fi it asks about). The alternatives: `pose == .laptop ||
    /// pose == .flatPortrait` here keeps it sideways; dropping StreamScreen's `.duoStatusBar` line
    /// keeps it everywhere.
    public static func hidesStatusBar(_ pose: Pose) -> Bool {
        pose == .laptop || pose == .flatPortrait || pose == .book || pose == .flatLandscape
    }

    /// "book, the fold x 455.5–495.5 in the way, 951×669", for the DEBUG console.
    public func describe(_ size: CGSize) -> String {
        func n(_ v: CGFloat) -> String { v == v.rounded() ? String(Int(v)) : String(format: "%.1f", Double(v)) }
        var words = pose(size).rawValue
        if let fold {
            let along = fold.height > fold.width ? "x \(n(fold.minX))–\(n(fold.maxX))" : "y \(n(fold.minY))–\(n(fold.maxY))"
            words += ", the fold \(along) " + (foldActive ? "in the way" : "flat")
        }
        return words + ", \(n(size.width))×\(n(size.height))"
    }
}

// MARK: - The laptop pose: the crease across a screen held upright

extension DuoPosture {
    /// The fold across a screen held upright, its top and bottom edges. Known: the band of the
    /// laptop pose, else none (open flat nothing pins the split). Inferred, as before iOS 27.1: the
    /// middle of a screen taller than wide, 600 to 740 pt wide and under 1100 tall (the half-folded
    /// Duo as Sill's first numbers, 710×1000, guessed it), as a band of no height.
    public static func crease(_ size: CGSize, _ fold: FoldInfo) -> (top: CGFloat, bottom: CGFloat)? {
        switch fold {
        case .inferred:
            guard size.height > size.width, size.width >= 600, size.width < 740, size.height < 1100 else { return nil }
            return (size.height / 2, size.height / 2)
        case .known:
            guard let band = fold.horizontalBand else { return nil }
            return (band.minY, band.maxY)
        }
    }

    /// The room above a fold the device reported across the screen (the laptop pose), from the
    /// screen's top: the connect screen's column lives and scrolls there, so that a long list or a
    /// card never runs onto the fold. Nil for the inferred crease (as before iOS 27.1, where the
    /// column is only centred in the top half) and without a fold across.
    public static func roomAboveFold(_ size: CGSize, _ fold: FoldInfo) -> CGFloat? {
        guard case .known = fold, let crease = crease(size, fold) else { return nil }
        return max(0, crease.top)
    }

    /// The portrait halves' split (the inner display upright, an iPad's window): how tall the
    /// picture's pane is, from the top, and where the controls begin.
    public struct PortraitSplit: Equatable, Sendable {
        public var picture: CGFloat
        public var controls: CGFloat

        public init(picture: CGFloat, controls: CGFloat) {
            self.picture = picture
            self.controls = controls
        }
    }

    /// The picture pane's padding round the picture (PortraitStreamScreen's `picturePane.padding(8)`).
    public static let paneInset: CGFloat = 8
    /// Open flat, the picture pane is never shorter than this, and leaves the trackpad at least that.
    public static let minimumPane: CGFloat = 160
    public static let minimumTrackpad: CGFloat = 200
    /// 16:10, the shape of most Macs' displays and windows.
    public static let defaultAspect: CGFloat = 1.6

    /// - Inferred (before iOS 27.1, an iPad): at the middle, as before.
    /// - The laptop pose (approved (b1)): the picture above the fold, the controls below it, at the
    ///   fold's real band (whole points, never into it).
    /// - Open flat upright (approved (b2)): nothing pins the split. The pane takes the picture's
    ///   shape across the screen's width (`aspect`, width over height), between `minimumPane` and
    ///   what leaves the controls (`controls`, their rows but the trackpad) a `minimumTrackpad`; the
    ///   trackpad grows into the rest.
    public static func portraitSplit(_ size: CGSize, _ fold: FoldInfo, aspect: CGFloat, controls: CGFloat) -> PortraitSplit {
        switch fold {
        case .inferred:
            let half = (size.height / 2).rounded()
            return PortraitSplit(picture: half, controls: half)
        case .known:
            if let band = fold.horizontalBand {
                let top = max(0, band.minY.rounded(.down))
                let bottom = min(size.height, band.maxY.rounded(.up))
                return PortraitSplit(picture: top, controls: max(top, bottom))
            }
            let pictureWidth = max(0, size.width - 2 * paneInset)
            let natural = (pictureWidth / max(aspect, 0.1)).rounded() + 2 * paneInset
            let most = max(0, size.height - controls - minimumTrackpad)
            let least = min(minimumPane, most)
            let pane = min(max(natural, least), most)
            return PortraitSplit(picture: pane, controls: pane)
        }
    }

    /// The pane's shape open flat: the picture's own (`video`, in pixels) while the Mac keeps the
    /// window's shape; 16:10 before there is a picture, and while the Mac fits the window to the pane
    /// (a window with Aa set, or on the virtual display), so the pane never follows a shape it gave
    /// the window itself (an app's least size would shrink the pane step by step).
    public static func paneAspect(video: CGSize, fitsWindowToPane: Bool) -> CGFloat {
        guard !fitsWindowToPane, video.width > 0, video.height > 0 else { return defaultAspect }
        return video.width / video.height
    }
}

// MARK: - The inner display upright with the software keyboard up: the key row alone, or the toggle (#215)

extension DuoPosture {
    /// The software keyboard's glass as Sill knows it, in the screen's space: where it begins, or nil while
    /// Sill cannot tell (in the laptop pose, before a reading since the last change, or with only one that
    /// cannot be a keyboard).
    public struct KeyboardGlass: Equatable, Sendable {
        public var top: CGFloat?

        public init(top: CGFloat?) {
            self.top = top
        }
    }

    /// The top of `frame` when it can be the software keyboard's glass on a screen of `size`: as wide as the
    /// screen (within a point), down to its foot (within a point), of some height, and beginning under
    /// `controlsTop` (in the laptop pose the fold's lower edge: nothing of a keyboard is ever over it, and
    /// UIKit's page begins over it, at the fold's top edge); else nil.
    public static func plausibleGlass(_ frame: CGRect?, size: CGSize, controlsTop: CGFloat) -> CGFloat? {
        guard let frame, frame.height > 0, abs(frame.width - size.width) <= 1, abs(frame.maxY - size.height) <= 1,
              frame.minY > controlsTop, frame.minY < size.height else { return nil }
        return frame.minY
    }

    /// Where the glass begins, in the screen's space; nil while no keyboard is up (`reported`, the top UIKit
    /// reports, nil or at or below the foot).
    /// - Open flat (`laptop` false) UIKit reports every keyboard as itself, live: its top.
    /// - In the laptop pose UIKit reports every keyboard as the whole lower page, (0, 455.5, 669×495.5) on
    ///   the Duo, whatever it draws at the foot (the English keyboard from 555, the emoji and Chinese
    ///   (Pinyin) ones from 506; the iOS 27.1 simulator), and the begin frame of a switch's report is UIKit's
    ///   last committed frame, the keyboard left or an older one. So only a reading tells: `read`, the begin
    ///   frame of the report Sill provokes by reloading its input views, which is the keyboard up at that
    ///   moment (KeyboardFrameMonitor), taken since the last change. None yet, or none that can be a
    ///   keyboard (`plausibleGlass`): not known.
    public static func keyboardGlass(reported: CGFloat?, read: CGRect?, size: CGSize, controlsTop: CGFloat, laptop: Bool) -> KeyboardGlass? {
        guard let reported, reported < size.height else { return nil }
        guard laptop else { return KeyboardGlass(top: reported) }
        return KeyboardGlass(top: plausibleGlass(read, size: size, controlsTop: controlsTop))
    }

    /// The keyboard as its own views place it (KeyboardFrameMonitor's look, no side effects): of `frames`,
    /// the frames on the screen of the views in the scene's windows other than Sill's (the keyboard's: a
    /// container and the remote keyboard's placeholder, found by their geometry alone), the first as wide as
    /// the screen (within a point) and down to its foot whose top is more than a point under the top UIKit
    /// reports (`reported`). In the laptop pose UIKit reports the page (from the fold's top edge, 455.5)
    /// while these views sit where the keyboard is drawn, updated with each show and each switch as UIKit
    /// posts its report (the iOS 27.1 simulator: English 555, emoji 507 for a glass at 506); once anything
    /// has reloaded the input views they are the page as well, and tell nothing (nil).
    public static func keyboardLook(_ frames: [CGRect], reported: CGRect?, screen: CGSize) -> CGRect? {
        guard let reported else { return nil }
        return frames.first { frame in
            frame.height > 0 && abs(frame.width - screen.width) <= 1 && abs(frame.maxY - screen.height) <= 1
                && frame.minY > reported.minY + 1 && frame.minY < screen.height
        }
    }

    /// Whether looks are off: UIKit's own report of the keyboard a switch left (`begin`, its frame as UIKit
    /// last committed it) begins more than 1.5 pt from where the last look put that keyboard (`lastLook`).
    /// On the simulator they agree within a point but around the emoji search, after which the views sit
    /// 9–10 pt under the glass (English read at 564 for a glass at 555).
    public static func keyboardLookIsOff(lastLook: CGRect?, begin: CGRect?) -> Bool {
        guard let lastLook, let begin, begin.height > 0, !begin.isNull else { return false }
        return abs(lastLook.minY - begin.minY) > 1.5
    }

    /// When KeyboardFrameMonitor looks again after a change (each change restarts them), in seconds: looks
    /// cost nothing, and a late update of the keyboard's views must not matter.
    public static let keyboardLookDelays: [Double] = [0.02, 0.06, 0.15, 0.4, 1, 2]
    /// How long after UITextInputMode's notification a switch's own report may come (55–190 ms on the
    /// simulator) before the keyboard is read by reloads instead: a switch with no report (the emoji search
    /// left; two keyboards of one height) leaves the keyboard's views where they were.
    public static let keyboardSwitchReportWait: Double = 0.4

    /// Whether the key row fits between the controls' top and a glass at `glassTop` (both on the same
    /// screen): caps of `keyboardRowLeast` with `keyboardRowMargins` of black.
    public static func keyboardRowFits(glassTop: CGFloat, controlsTop: CGFloat) -> Bool {
        glassTop - controlsTop >= keyboardRowLeast + keyboardRowMargins
    }

    /// What Sill remembers of the keyboards it has read in the laptop pose, to decide at once at a show or a
    /// switch and let the reading that follows correct it (KeyboardFrameMonitor): the height of each input
    /// mode's letters keyboard as last read (`letters`, by `keyboardHintKey`: the mode and the screen's width),
    /// and the height of the other keyboard a switch within one mode brings (`other`, by the width: the emoji
    /// keyboard; iOS 27's emoji keyboard is no input mode of its own) as last read. Filled only by readings,
    /// never by hand, and trusted only until the next reading; kept across launches (`Sill.keyboardHints`,
    /// never sent).
    public struct KeyboardHints: Equatable, Codable, Sendable {
        public var letters: [String: Double] = [:]
        public var other: [String: Double] = [:]

        public init(letters: [String: Double] = [:], other: [String: Double] = [:]) {
            self.letters = letters
            self.other = other
        }
    }

    /// What came before a reading, for what it teaches and what to assume: a show, a switch to another input
    /// mode (the Globe key), a switch within the mode (😀, ABC, the emoji search), anything else (a fold,
    /// coming back to the front).
    public enum KeyboardCause: Equatable, Sendable { case show, modeChange, sameMode, other }

    public static func keyboardHintKey(mode: String?, width: CGFloat) -> String { "\(mode ?? "")@\(Int(width.rounded()))" }
    public static func keyboardWidthKey(_ width: CGFloat) -> String { "@\(Int(width.rounded()))" }

    /// Two keyboard heights are the same keyboard within 1.5 pt (a look puts the emoji keyboard at 444 where
    /// a reload reads 445).
    public static func sameKeyboard(_ a: Double?, _ b: Double?) -> Bool {
        guard let a, let b else { return false }
        return abs(a - b) < 1.5
    }

    /// The hints after a reading of `height`, `cause` the change before it and `before` the height read
    /// before that change: a show's or another input mode's first reading is the mode's letters keyboard
    /// (unless it is the other keyboard as last read: iOS may bring that back at a show); after a switch
    /// within the mode, a reading that is neither the keyboard before it nor the letters keyboard is the
    /// other one. Anything else teaches nothing.
    public static func keyboardHints(_ hints: KeyboardHints, after height: Double, cause: KeyboardCause, before: Double?,
                              key: String, widthKey: String) -> KeyboardHints {
        var learned = hints
        switch cause {
        case .show, .modeChange:
            if sameKeyboard(height, hints.other[widthKey]), !sameKeyboard(height, hints.letters[key]) { return hints }
            learned.letters[key] = height
        case .sameMode:
            guard !sameKeyboard(height, before), !sameKeyboard(height, hints.letters[key]) else { return hints }
            learned.other[widthKey] = height
        case .other:
            return hints
        }
        return learned
    }

    /// The keyboard height to assume at once at a change, before it is read (nil: none): a show, or a switch
    /// to another input mode: that mode's letters keyboard; a switch within the mode: from its letters
    /// keyboard the other one, from anything else its letters keyboard (ABC; the emoji search, which the
    /// reading that follows closes).
    public static func keyboardPrediction(cause: KeyboardCause, current: Double?, hints: KeyboardHints, key: String, widthKey: String) -> Double? {
        switch cause {
        case .show, .modeChange: return hints.letters[key]
        case .sameMode:
            guard let letters = hints.letters[key] else { return nil }
            return sameKeyboard(current, letters) ? hints.other[widthKey] : letters
        case .other: return nil
        }
    }

    /// What started the readings: a report of the keyboard animating (`animating`, a will-show or
    /// will-change with its animation's duration: the keyboard coming), the report that ends that animation
    /// (`animated`: did-show, did-change), or anything else (a switch, a fold, coming back to the front, a
    /// report without an animation).
    public enum KeyboardChange: Equatable, Sendable {
        case animating(Double)
        case animated
        /// The screen folded into the laptop pose with the keyboard up (or unfolded).
        case fold
        case other
    }

    /// When KeyboardFrameMonitor reloads the input views to read the keyboard after a change, in seconds
    /// after it (each change restarts them), in the world where only a reload tells (the keyboard's views
    /// are the page: something reloaded the input views before): a reload made while the keyboard animates
    /// is never answered (the iOS 27.1 simulator), so a coming keyboard is read as its animation ends (the
    /// did-show), with reloads after the animation's length in case that report never comes; after a
    /// switch every 40–70 ms from 50 ms on (the first reload that runs after UITextInputMode's notification,
    /// 60–120 ms after it, already returns the keyboard brought), the early ones only until a reading differs
    /// from the glass before the change and one more confirms it (`keyboardReadsAgain`); then two late ones,
    /// always, so that a late or missing report does not matter.
    public static func keyboardReadDelays(after change: KeyboardChange) -> [Double] {
        switch change {
        case .animating(let duration): return [duration + 0.02, duration + 0.1, 1.5, 2.5]
        case .animated: return [0.01, 0.06, 1, 2]
        case .fold: return [0.15, 0.3, 0.45, 0.6, 0.8, 1, 1.5, 2]
        case .other: return [0.05, 0.09, 0.13, 0.18, 0.25, 0.32, 1, 2]
        }
    }

    /// How long nothing stands in while the first reading after a change is on its way (`keyboardSettle`;
    /// after a fold longer: the first readings there are stale, `keyboardReadingIsStale`).
    public static func keyboardSettle(after change: KeyboardChange) -> Double { change == .fold ? 1.2 : keyboardSettle }

    /// After a fold (`staleUntil`, two seconds), UIKit's reload report goes on giving the keyboard as it was in
    /// the other pose for about a second (open flat's English (0, 640, 669×311) and emoji (0, 553, 669×398) in
    /// the laptop pose; the iOS 27.1 simulator, 2026-11-11): a reading within half a point of the frame UIKit
    /// reported before the fold (`staleFrame`) is that, and no reading.
    public static func keyboardReadingIsStale(_ begin: CGRect, staleFrame: CGRect?, at: Double, staleUntil: Double) -> Bool {
        guard let staleFrame, at < staleUntil else { return false }
        return abs(begin.minY - staleFrame.minY) < 0.5 && abs(begin.height - staleFrame.height) < 0.5
    }
    /// The late reloads of `keyboardReadDelays` (at a second and more): always made.
    public static let keyboardLateRead: Double = 1

    /// A report this soon after Sill reloaded its input views is that reload's (25–70 ms on the simulator),
    /// so its begin frame is the reading (`keyboardReportIsReading`).
    public static let keyboardReadWindow: Double = 0.5
    /// How long after the first of a run of changes nothing stands in while a reading is on its way, at
    /// most: then the toggle, if there is still no reading.
    public static let keyboardSettle: Double = 0.8

    /// Whether a keyboard report at `at` is the reading of the reload Sill made at `reloadedAt` (nil: none
    /// since the last change, UITextInputMode's notification among the changes): within
    /// `keyboardReadWindow`, with a begin frame (`begin`) of some height, not animated (a reload's report has
    /// no animation; a show's has, and a reload made while the keyboard comes is not answered), and never a
    /// hide. Anything else is a change.
    public static func keyboardReportIsReading(at: Double, reloadedAt: Double?, hiding: Bool, animated: Bool, begin: CGRect?) -> Bool {
        guard !hiding, !animated, let begin, begin.height > 0, !begin.isNull, let reloadedAt, at >= reloadedAt else { return false }
        return at - reloadedAt < keyboardReadWindow
    }

    /// Whether an early reload is still needed after the readings since the last change (`readings`, one per
    /// reload that was answered, oldest first): while none differs from the glass before the change (`before`,
    /// within half a point; none before: any reading differs), and once more after the first that does, to
    /// confirm it. A reading equal to the glass on screen changes nothing on screen.
    public static func keyboardReadsAgain(_ readings: [CGRect], before: CGRect?) -> Bool {
        func same(_ a: CGRect, _ b: CGRect?) -> Bool {
            guard let b else { return false }
            return abs(a.minY - b.minY) < 0.5 && abs(a.height - b.height) < 0.5 && abs(a.width - b.width) < 0.5
        }
        guard let first = readings.firstIndex(where: { !same($0, before) }) else { return true }
        return readings.count - first < 2
    }

    /// The key row alone above the keyboard (Noah, 2026-10-27, "Let's start with A"): in the laptop pose its
    /// caps as tall as the room under the fold allows less 8 (`keyboardRowMargins`), at most
    /// `keyboardRowMost`, with as much black above as below; open flat `keyboardRowFlat` tall, 4 pt above the
    /// glass (`keyboardRowGlassGap`).
    public static let keyboardRowMost: CGFloat = 58
    public static let keyboardRowMargins: CGFloat = 8
    /// The least caps: Apple's least touch target (44 pt, the Human Interface Guidelines' "Buttons"). A room
    /// under 52 in the laptop pose (44 and the 8 of black) gets no row but the toggle: the 445 pt keyboards
    /// (emoji, Chinese Pinyin; their glass at 506, 10 pt under the fold).
    public static let keyboardRowLeast: CGFloat = 44
    /// Open flat, the caps of the row under the English keyboard in the laptop pose (4 + 51 + 4), and the
    /// black between them and the glass.
    public static let keyboardRowFlat: CGFloat = 51
    public static let keyboardRowGlassGap: CGFloat = 4
    /// Between the row's caps (twelve ≈ 48 pt wide across 641; the halves' key row keeps its 8).
    public static let keyboardRowGap: CGFloat = 6
    /// The toggle (Noah, 2026-11-10: "surface a small toggle on the top screen for the keyboard, and thats
    /// it"): a 44 pt button, its bottom 8 pt above the picture pane's bottom edge, in its leading corner.
    public static let keyboardToggleSize: CGFloat = 44
    public static let keyboardToggleInset: CGFloat = 8

    /// What stands in for the window bar and the key row while the person's software keyboard covers them.
    public struct KeyboardStandIn: Equatable, Sendable {
        /// The key row alone, its caps in the screen's space; nil where it would not be in view.
        public var row: CGRect?
        /// The Keyboard toggle on the picture's corner (`keyboardToggle`), which puts the keyboard away.
        public var toggle: Bool

        public init(row: CGRect?, toggle: Bool) {
            self.row = row
            self.toggle = toggle
        }
    }

    /// The inner display held upright while the person's software keyboard is up and its glass leaves the
    /// window bar and the key row no room (`standardRows`, what they take from `controlsTop`):
    /// - The laptop pose (the fold across, `controlsTop` its lower edge, 496): while the room under the fold
    ///   to the glass holds caps of `keyboardRowLeast` with 8 of black, the key row there, its caps the room
    ///   less 8, at most 58, the black above and below alike (whole points above, the odd point below):
    ///   4 + 51 + 4 under the Duo's English keyboard (59 pt), 4 + 44 + 4 at 52, 8 + 58 + 8 at 74. Else the
    ///   toggle: the emoji keyboard and Pinyin (445 pt, the glass at 506, 10 pt under the fold). Noah,
    ///   2026-11-10: "If the keyboard is regular as we have done, we keep the compact view. If for some
    ///   reason that would be covered up (i.e. emoji keyboard) surface a small toggle on the top screen".
    /// - Open flat (no fold across; `controlsTop` the picture pane's foot): UIKit reports the keyboard as
    ///   itself, so the key row stands `keyboardRowGlassGap` above its glass, `keyboardRowFlat` tall, never
    ///   above `controlsTop`; with no room for 44 pt caps there, the toggle.
    /// - The glass not known (`glass.top` nil): the toggle; while `settling` (a reading is on its way, at
    ///   most a moment after a change: KeyboardFrameMonitor), nothing in their place yet, so that neither the
    ///   toggle nor the row flashes before the reading puts the right one there.
    /// Nil, the halves as they are, off the inner display upright (the book pose, the cover, before
    /// iOS 27.1, an iPad), without a keyboard, and while the keyboard leaves the rows in view.
    public static func keyboardStandIn(size: CGSize, fold: FoldInfo, controlsTop: CGFloat, glass: KeyboardGlass?,
                                standardRows: CGFloat, sides: CGFloat, settling: Bool = false) -> KeyboardStandIn? {
        guard case .known(let band) = fold, band == nil || fold.horizontalBand != nil, size.height > size.width,
              let glass else { return nil }
        let width = max(0, size.width - 2 * sides)
        guard let top = glass.top else { return KeyboardStandIn(row: nil, toggle: !settling) }
        guard top < size.height else { return nil }
        let room = top - controlsTop
        guard room < standardRows else { return nil }
        if fold.horizontalBand != nil {
            guard room - keyboardRowMargins >= keyboardRowLeast else { return KeyboardStandIn(row: nil, toggle: true) }
            let caps = min(keyboardRowMost, room - keyboardRowMargins)
            let above = ((room - caps) / 2).rounded(.down)
            return KeyboardStandIn(row: CGRect(x: sides, y: controlsTop + above, width: width, height: caps), toggle: false)
        }
        let caps = min(keyboardRowFlat, room - keyboardRowGlassGap)
        guard caps >= keyboardRowLeast else { return KeyboardStandIn(row: nil, toggle: true) }
        return KeyboardStandIn(row: CGRect(x: sides, y: top - keyboardRowGlassGap - caps, width: width, height: caps), toggle: false)
    }

    /// The toggle's place: inside the picture's pane (its drawn foot at `paneBottom`) at its bottom leading
    /// corner, its leading edge on the key row's (`sides` from the screen's leading edge): the left corner, and
    /// in a right-to-left layout the right one (PortraitStreamScreen places it from the leading edge). The
    /// clipboard's "Paste on ‹Mac›" chip takes the pane's bottom trailing corner (ClipboardPolicy.chipCorner),
    /// so the two never meet there (Noah, 2026-11-11: "Move the keyboard icon to the left corner instead").
    public static func keyboardToggle(paneBottom: CGFloat, sides: CGFloat) -> CGRect {
        CGRect(x: sides, y: paneBottom - keyboardToggleInset - keyboardToggleSize,
               width: keyboardToggleSize, height: keyboardToggleSize)
    }

    /// The clipboard chip's widest in the stream's pane (`panel`, in the stream screen's space), so that it never
    /// covers the Keyboard toggle (Noah, 2026-11-11: the two must never overlap). The pane less 8 on each side,
    /// as always; while the toggle shows in the pane's bottom band (`toggle`, in the same space; the chip's own
    /// corner is the other bottom one), at most the room beside the toggle on the chip's side (the wider side,
    /// whichever way the layout runs) less 8 at the pane's edge and 8 clear of the toggle. The chip's title
    /// truncates in the middle on its one line, so a long Mac name only shortens.
    public static func clipboardChipMaxWidth(panel: CGRect, toggle: CGRect?) -> CGFloat {
        let most = max(0, panel.width - 16)
        guard let toggle, toggle.intersects(panel), toggle.maxY > panel.maxY - 120 else { return most }
        let beside = max(panel.maxX - toggle.maxX, toggle.minX - panel.minX)
        return min(most, max(0, beside - 16))
    }

    /// A cap's width when `count` caps share `width` with the row's gaps.
    public static func keyboardRowCap(count: Int, width: CGFloat) -> CGFloat {
        guard count > 0 else { return 0 }
        return (width - CGFloat(count - 1) * keyboardRowGap) / CGFloat(count)
    }
}

// MARK: - The book pose: the fold down the middle of a screen held sideways

extension DuoPosture {
    /// The landscape bar in the book pose (approved (a)): Apps, the thumbnails, then the right group
    /// of buttons against the trailing edge, and nothing on the fold's band.
    public struct BookBar: Equatable, Sendable {
        public var buttonWidth: CGFloat
        public var gap: CGFloat
        /// The strip's width, so that it ends a gap short of the band; nil when there is no band in
        /// the bar (the strip as before).
        public var stripWidth: CGFloat?
        /// Whether the right group begins past the band (false only when no step makes it).
        public var clears: Bool

        public init(buttonWidth: CGFloat, gap: CGFloat, stripWidth: CGFloat?, clears: Bool) {
            self.buttonWidth = buttonWidth
            self.gap = gap
            self.stripWidth = stripWidth
            self.clears = clears
        }
    }

    /// The least gap the right group steps down to.
    public static let minimumGap: CGFloat = 6

    /// The bar `width` wide, its `padding` at each end, its buttons `buttonWidth` wide with `gap`
    /// between everything, and a right group of `buttons` (Menus may come: count it). The group
    /// keeps its size while it begins past the band; else it takes `compactButtonWidth` (the
    /// approved step), then smaller gaps, down to `minimumGap`. The strip ends a gap short of the
    /// band. (Settings, a panel under the bar's end until 2026-11-18, is a whole-screen pane now, which keeps
    /// off the band by itself: SettingsPane.)
    public static func bookBar(width: CGFloat, fold: FoldInfo, padding: CGFloat, gap: CGFloat, buttonWidth: CGFloat,
                        compactButtonWidth: CGFloat, buttons: Int) -> BookBar {
        let unchanged = BookBar(buttonWidth: buttonWidth, gap: gap, stripWidth: nil, clears: true)
        guard let band = fold.verticalBand, buttons > 0, band.minX > padding, band.maxX < width - padding else { return unchanged }
        let count = CGFloat(buttons)
        func start(_ button: CGFloat, _ g: CGFloat) -> CGFloat { width - padding - count * button - (count - 1) * g }
        var button = buttonWidth, g = gap
        if start(button, g) < band.maxX { button = min(button, compactButtonWidth) }
        if start(button, g) < band.maxX, buttons > 1 {
            let room = ((width - padding - count * button - band.maxX) / (count - 1)).rounded(.down)
            g = max(minimumGap, min(g, room))
        }
        let stripStart = padding + button + g          // after Apps
        let strip = max(0, band.minX - g - stripStart)
        return BookBar(buttonWidth: button, gap: g, stripWidth: strip, clears: start(button, g) >= band.maxX)
    }

    /// Something `width` wide at `x` on a screen `screenWidth` wide, kept off a vertical fold's band
    /// (a tour card): moved as little as it takes, against the fold, onto the page its middle is on
    /// (the leading one on a tie) when that page holds it within `margin` of the screen's edge, else
    /// onto the other page when that one does; unchanged when it is clear of the band, or when no
    /// page holds it.
    public static func offTheFold(x: CGFloat, width: CGFloat, screenWidth: CGFloat, margin: CGFloat, fold: FoldInfo) -> CGFloat {
        guard let band = fold.verticalBand, x < band.maxX, x + width > band.minX else { return x }
        let leadingFits = width <= band.minX - margin
        let trailingFits = width <= screenWidth - margin - band.maxX
        let leading = band.minX - width, trailing = band.maxX
        if x + width / 2 <= band.midX {
            if leadingFits { return leading }
            if trailingFits { return trailing }
        } else {
            if trailingFits { return trailing }
            if leadingFits { return leading }
        }
        return x
    }

    /// Where the window lights' menu goes (WindowLightsMenu), `size` and centred on its thumbnail at
    /// `x`, on the side `below` says, `gap` from it: kept off the fold, beside a vertical one onto a
    /// page (`offTheFold`, 8 pt from the screen's edge), and below its thumbnail when above it would
    /// sit on a horizontal one (the laptop pose, whose window bar is just under the fold).
    public static func lightsMenu(x: CGFloat, below: Bool, thumbnail: CGRect, size: CGSize, gap: CGFloat, screenWidth: CGFloat,
                           fold: FoldInfo) -> (x: CGFloat, y: CGFloat, below: Bool) {
        func rect(below: Bool) -> CGRect {
            CGRect(x: x - size.width / 2, y: below ? thumbnail.maxY + gap : thumbnail.minY - gap - size.height,
                   width: size.width, height: size.height)
        }
        var down = below
        if !down, let band = fold.horizontalBand, rect(below: false).intersects(band) { down = true }
        let left = offTheFold(x: x - size.width / 2, width: size.width, screenWidth: screenWidth, margin: 8, fold: fold)
        return (left + size.width / 2, rect(below: down).midY, down)
    }

    /// The page beside a vertical fold that `target`'s middle is on (the leading one on a tie, as
    /// `offTheFold` decides), less the margin at the screen's edge: the most a card about it may be
    /// wide, so that it stays beside what it points at (with the status bar's strip shown, 867 pt,
    /// the trailing page is 355.5 and a 360 pt card about Settings would otherwise go to the far
    /// page). Without a target, the wider page. Nil without a vertical fold.
    public static func pageWidth(screenWidth: CGFloat, margin: CGFloat, fold: FoldInfo, for target: CGRect? = nil) -> CGFloat? {
        guard let band = fold.verticalBand else { return nil }
        let leading = max(0, band.minX - margin), trailing = max(0, screenWidth - margin - band.maxX)
        guard let target, !target.isNull else { return max(leading, trailing) }
        return target.midX <= band.midX ? leading : trailing
    }

    /// The connect screen's column across the book pose's fold: centred in the leading page while
    /// it holds the column with 16 pt each side; elsewhere, as before, centred in the screen (at
    /// least 16 pt from its leading edge).
    public static func columnX(columnWidth: CGFloat, screenWidth: CGFloat, fold: FoldInfo) -> CGFloat {
        let centred = max(16, (screenWidth - columnWidth) / 2)
        guard let band = fold.verticalBand, columnWidth + 32 <= band.minX else { return centred }
        return max(16, (band.minX - columnWidth) / 2)
    }

    /// The leading page's width, for content placed on it (the pairing overlay), when a vertical
    /// fold divides the screen.
    public static func leadingPage(_ fold: FoldInfo) -> CGFloat? {
        fold.verticalBand.map { max(0, $0.minX) }
    }
}

// MARK: - The harness's stand-in (-DarkoLayout and -DarkoHinge)

extension DuoPosture {
    /// The named space a harness's fake display defines, in which its stand-in fold is given.
    public static let displaySpace = "darko.display"

    /// The hinge `-DarkoHinge closed|half|flat` stands in for (any case); nil for anything else.
    public static func hinge(argument: String?) -> Hinge? {
        switch argument?.lowercased() {
        case "closed"?: return .closed
        case "half"?: return .partiallyOpen
        case "flat"?: return .fullyOpen
        default: return nil
        }
    }

    /// The fake screen's size `-DarkoLayout WxH` asks for, in points ("669x951", "951X669"): nil
    /// unless it is two positive numbers.
    public static func layout(argument: String?) -> CGSize? {
        guard let parts = argument?.lowercased().split(separator: "x", omittingEmptySubsequences: false),
              parts.count == 2,
              let width = Double(parts[0]), let height = Double(parts[1]),
              width > 0, height > 0, width.isFinite, height.isFinite else { return nil }
        return CGSize(width: width, height: height)
    }

    /// The fold the inner display reports, for the stand-in: 40 pt (20 each side of the crease)
    /// across the middle of the screen's longer side, in the display's own space.
    public static func standInFold(_ size: CGSize) -> CGRect {
        size.width > size.height ? CGRect(x: size.width / 2 - 20, y: 0, width: 40, height: size.height)
                                 : CGRect(x: 0, y: size.height / 2 - 20, width: size.width, height: 40)
    }

    /// The safe area (top, leading, bottom, trailing) each of the Duo's displays gives Sill, as the
    /// probe measured it on the iOS 27.1 simulator: the inner display with its status bar, a strip
    /// of 84 pt at the side sideways and 82 at the top upright, and the home indicator's 34; with the
    /// status bar hidden (the stream screen on the inner display, `hidesStatusBar`), the 34 alone; the cover its
    /// camera's 84 pt strip at the right upright and at the left on its side (the duorig pose
    /// closed-side), and the 34, either way. Nil for any other size.
    public static func displayInsets(_ size: CGSize, statusBarHidden: Bool = false) -> (top: CGFloat, leading: CGFloat, bottom: CGFloat, trailing: CGFloat)? {
        switch (size.width, size.height) {
        case (951, 669): return statusBarHidden ? (0, 0, 34, 0) : (0, 0, 34, 84)
        case (669, 951): return statusBarHidden ? (0, 0, 34, 0) : (82, 0, 34, 0)
        case (466, 678): return (0, 0, 34, 84)
        case (678, 466): return (0, 84, 34, 0)
        default: return nil
        }
    }

    /// What a layout harness's launch arguments stand in for, since simctl has no hinge control and
    /// this is the only way to put a headless run in a pose (the app gates it behind `#if DEBUG`):
    ///
    /// * `-DarkoLayout WxH` — required; the fake screen's size in points. At the Duo's four sizes
    ///   (951x669, 669x951, 466x678, 678x466) the fake screen has that display's safe area
    ///   (`insets(streamScreen:)`, from `displayInsets`); every other size has none.
    /// * `-DarkoHinge closed|half|flat` — stands in for the Duo's hinge (iOS 27.1's `onHingeChange`)
    ///   and its fold (the `.division` reserved region): `half` the fold in the way, 40 pt across the
    ///   middle of the fake screen's longer side (the book pose sideways, the laptop pose upright);
    ///   `flat` the same fold, open flat; `closed` none, as on the cover. Without it the harness knows
    ///   no hinge, on the Duo's simulator too, and every layout is what the size alone gives.
    ///
    /// Each flag's value is the argument after it, and the last one given wins, as in the
    /// `UserDefaults` argument domain (`layoutKey`/`hingeKey` read the same values from there).
    public struct HarnessStandIn: Equatable, Sendable {
        /// The `UserDefaults` keys of the two arguments, and the flags as they are passed.
        public static let layoutKey = "DarkoLayout"
        public static let hingeKey = "DarkoHinge"
        public static let layoutFlag = "-" + layoutKey
        public static let hingeFlag = "-" + hingeKey

        /// The fake screen's size in points.
        public var size: CGSize
        /// The hinge stood in for, nil for none.
        public var hinge: Hinge?

        public init(size: CGSize, hinge: Hinge? = nil) {
            self.size = size
            self.hinge = hinge
        }

        /// From the two arguments' values: nil without a valid layout. A hinge argument that is not
        /// `closed`, `half` or `flat` is no hinge.
        public init?(layout: String?, hinge: String?) {
            guard let size = DuoPosture.layout(argument: layout) else { return nil }
            self.init(size: size, hinge: DuoPosture.hinge(argument: hinge))
        }

        /// From a process's arguments (`ProcessInfo.processInfo.arguments`): nil without a valid
        /// `-DarkoLayout`.
        public init?(arguments: [String]) {
            self.init(layout: Self.value(of: Self.layoutFlag, in: arguments),
                      hinge: Self.value(of: Self.hingeFlag, in: arguments))
        }

        /// This process's stand-in, if it was launched with one.
        public static var launched: HarnessStandIn? { HarnessStandIn(arguments: ProcessInfo.processInfo.arguments) }

        /// The fold the stand-in reports, in the fake display's own space (`displaySpace`): the
        /// inner display's 40 pt band half-folded or open flat; none closed (the cover) or without a
        /// hinge.
        public var fold: CGRect? {
            guard let hinge, hinge != .closed else { return nil }
            return DuoPosture.standInFold(size)
        }

        /// The posture a screen filling the fake display reads (`DuoPosture.read` moves the fold into
        /// a smaller view's own space): unknown without a hinge, so that the Duo simulator's own fold
        /// never reaches a harnessed screen.
        public var posture: DuoPosture {
            guard let hinge else { return .unknown }
            return DuoPosture(hinge: hinge, fold: fold)
        }

        /// The fake screen's safe area, (top, leading, bottom, trailing): the Duo's display's own at its
        /// four sizes, with the status bar as darko shows it there: hidden on the stream screen
        /// (`streamScreen`) with the hinge open, every pose (`hidesStatusBar`), shown on every other
        /// screen and the cover. Nil at any other size.
        public func insets(streamScreen: Bool) -> (top: CGFloat, leading: CGFloat, bottom: CGFloat, trailing: CGFloat)? {
            let hidden = streamScreen && DuoPosture.hidesStatusBar(DuoPosture(hinge: hinge ?? .unknown).pose(size))
            return DuoPosture.displayInsets(size, statusBarHidden: hidden)
        }

        /// The argument after the last `flag`, nil when there is none.
        static func value(of flag: String, in arguments: [String]) -> String? {
            guard let i = arguments.lastIndex(of: flag) else { return nil }
            let next = arguments.index(after: i)
            return next < arguments.endIndex ? arguments[next] : nil
        }
    }
}
