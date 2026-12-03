// The client's layout from device form and Duo posture (UI blueprint §8). Pure: the app reads the posture with
// SillPosture (Apache-2.0, a separate package) and hands it over as a `PostureInput`, so DarkoKit never depends on
// SillDerived.
import CoreGraphics

/// What kind of device the app runs on. Decided without a hardware-model list: an iPad by idiom, a Duo by a hinge
/// report (or the sticky "known Duo" flag set on the first one), anything else is a phone.
public enum DeviceForm: String, Sendable, Codable, CaseIterable {
    case phone, duo, pad
}

/// The horizontal size class, without SwiftUI.
public enum LayoutSizeClass: Sendable, Equatable {
    case compact, regular
}

/// A Duo posture, as the app's posture bridge reports it (Sill's `DuoPosture.pose(size)` plus its fold bands).
public struct PostureInput: Equatable, Sendable {
    public enum Pose: String, Sendable, CaseIterable {
        case closedUpright, closedSide, laptop, book, flatPortrait, flatLandscape, unknown
    }

    public var pose: Pose
    /// The fold band when the fold runs across the screen (laptop), in the window's points.
    public var horizontalBand: CGRect?
    /// The fold band when the fold runs down the screen (book), in the window's points.
    public var verticalBand: CGRect?
    /// The system has reported a hinge (posture.hinge != .unknown).
    public var hingeReported: Bool

    public init(pose: Pose, horizontalBand: CGRect? = nil, verticalBand: CGRect? = nil, hingeReported: Bool = true) {
        self.pose = pose
        self.horizontalBand = horizontalBand
        self.verticalBand = verticalBand
        self.hingeReported = hingeReported
    }

    public static let unknown = PostureInput(pose: .unknown, hingeReported: false)
}

/// Where the session UI is laid out.
public enum ClientLayout: Equatable, Sendable {
    case pad
    case phonePortrait
    case phoneLandscape
    case duoFlatPortrait
    case duoFlatLandscape
    /// Half open, fold across: picture above the fold, input deck below.
    case duoLaptop(fold: CGRect)
    /// Half open, fold down the middle: controls clear the fold band.
    case duoBook(fold: CGRect)
    /// Folded shut, on the outer screen: geometry frozen, the dialog view.
    case duoCover

    /// The layout without its fold rectangle, for comparing postures.
    public enum Kind: String, Sendable, CaseIterable {
        case pad, phonePortrait, phoneLandscape, duoFlatPortrait, duoFlatLandscape, duoLaptop, duoBook, duoCover
    }

    public var kind: Kind {
        switch self {
        case .pad: .pad
        case .phonePortrait: .phonePortrait
        case .phoneLandscape: .phoneLandscape
        case .duoFlatPortrait: .duoFlatPortrait
        case .duoFlatLandscape: .duoFlatLandscape
        case .duoLaptop: .duoLaptop
        case .duoBook: .duoBook
        case .duoCover: .duoCover
        }
    }

    public var isCover: Bool { self == .duoCover }

    /// The Duo open on its inner screen (any posture but the cover).
    public var isDuoInner: Bool {
        switch self {
        case .duoFlatPortrait, .duoFlatLandscape, .duoLaptop, .duoBook: true
        default: false
        }
    }

    public var isPhone: Bool { self == .phonePortrait || self == .phoneLandscape }

    /// The layout shows the input deck (click column, trackpad, modifier band) below the picture.
    public var hasDeck: Bool {
        switch self {
        case .phonePortrait, .duoFlatPortrait, .duoLaptop: true
        default: false
        }
    }

    /// The fold band nothing interactive may sit on.
    public var foldBand: CGRect? {
        switch self {
        case let .duoLaptop(fold), let .duoBook(fold): fold
        default: nil
        }
    }
}

public enum ClientLayoutResolver {
    /// The division band's thickness when the posture reader gives none (Sill's measured 40 pt band).
    public static let defaultFoldThickness: CGFloat = 40

    /// pad by idiom; duo when a hinge has been reported or the sticky flag says so; phone otherwise.
    public static func deviceForm(isPad: Bool, hingeReported: Bool, knownDuo: Bool) -> DeviceForm {
        if isPad { return .pad }
        if hingeReported || knownDuo { return .duo }
        return .phone
    }

    public static func resolve(form: DeviceForm, posture: PostureInput, size: CGSize,
                               horizontalSizeClass: LayoutSizeClass) -> ClientLayout {
        switch form {
        case .pad:
            return .pad
        case .phone:
            return size.width > size.height ? .phoneLandscape : .phonePortrait
        case .duo:
            switch posture.pose {
            case .closedUpright, .closedSide:
                return .duoCover
            case .laptop:
                return .duoLaptop(fold: posture.horizontalBand ?? defaultFoldBand(size: size, across: true))
            case .book:
                return .duoBook(fold: posture.verticalBand ?? defaultFoldBand(size: size, across: false))
            case .flatPortrait:
                return .duoFlatPortrait
            case .flatLandscape:
                return .duoFlatLandscape
            case .unknown:
                if horizontalSizeClass == .compact { return .duoCover }
                return size.width > size.height ? .duoFlatLandscape : .duoFlatPortrait
            }
        }
    }

    /// A centred fold band: across the screen (laptop) or down it (book).
    public static func defaultFoldBand(size: CGSize, across: Bool) -> CGRect {
        let t = defaultFoldThickness
        if across { return CGRect(x: 0, y: size.height / 2 - t / 2, width: size.width, height: t) }
        return CGRect(x: size.width / 2 - t / 2, y: 0, width: t, height: size.height)
    }
}

/// What a layout change asks of the session (UI blueprint §8, "Transition rules"). The session is always kept.
public struct LayoutTransition: Equatable, Sendable {
    /// `controller.releaseHeldInput()` and `trackpad.releaseAll()`.
    public var releasesHeldInput: Bool
    /// Entering the cover: stop sending geometry (`GeometryPolicy` returns nil there anyway).
    public var freezesGeometry: Bool
    /// Entering the cover: keep the inner screen's presentation to restore later.
    public var savesPresentation: Bool
    /// Leaving the cover: bring the saved presentation back.
    public var restoresPresentation: Bool
    /// After `settleDelay`, send a pane-sized request (only a `.fitted` source changes with the pane).
    public var resendsGeometryAfterSettle: Bool

    /// Geometry requests wait this long after a layout change (the iPad's `noteSizeMaybeSettled` pattern).
    public static let settleDelay: Double = 0.5

    public static let none = LayoutTransition(releasesHeldInput: false, freezesGeometry: false,
                                              savesPresentation: false, restoresPresentation: false,
                                              resendsGeometryAfterSettle: false)

    public static func between(_ old: ClientLayout?, _ new: ClientLayout, source: SourceSelection) -> LayoutTransition {
        guard let old, old != new else { return .none }
        let fitted = source.isFitted
        if old.kind == new.kind {
            // The same posture with a moved fold (hinge reports repeat while settling): relayout only.
            return LayoutTransition(releasesHeldInput: false, freezesGeometry: false, savesPresentation: false,
                                    restoresPresentation: false, resendsGeometryAfterSettle: fitted && !new.isCover)
        }
        if new.isCover {
            return LayoutTransition(releasesHeldInput: true, freezesGeometry: true, savesPresentation: true,
                                    restoresPresentation: false, resendsGeometryAfterSettle: false)
        }
        return LayoutTransition(releasesHeldInput: true, freezesGeometry: false, savesPresentation: false,
                                restoresPresentation: old.isCover, resendsGeometryAfterSettle: fitted)
    }
}
