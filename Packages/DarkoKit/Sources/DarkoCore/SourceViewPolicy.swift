// Source × View (UI blueprint §7, §9, §10). Source decides what is asked of the Host over the wire (geometry,
// display, window); View is purely local. `GeometryPolicy` is the only producer of `setRequestedGeometry` /
// `requestResize` arguments.
import CoreGraphics

/// What the Host shares.
public enum SourceSelection: Equatable, Sendable, Codable {
    /// Full Display.
    case display(DisplayGeometry)
    /// Single Window (nil = the picker is pending; `SingleWindowFlow`).
    case window(id: UInt32?)

    public var isFitted: Bool {
        if case .display(.fitted) = self { return true }
        return false
    }

    public var isPhysical: Bool {
        if case .display(.physical) = self { return true }
        return false
    }

    public var isWindow: Bool {
        if case .window = self { return true }
        return false
    }

    /// The Aa value when the source is `.fitted`.
    public var aa: Double? {
        if case let .display(.fitted(aa)) = self { return aa }
        return nil
    }
}

/// How a whole display is shared.
public enum DisplayGeometry: Equatable, Sendable, Codable {
    /// A virtual display made at pane ÷ aa points (Aa enabled; the monitor picker hidden, as the virtual display
    /// mirrors every display).
    case fitted(aa: Double)
    /// One physical display (nil = the Host's main one): Scale or Native (the monitor picker enabled).
    case physical(displayID: UInt32?, sizing: PhysicalSizing)
}

public enum PhysicalSizing: String, Sendable, Codable, CaseIterable {
    /// Geometry mode Scale at 1920 × 1080 @1 (Duo's `GeometryGuard`). A deliberate downscale, so never in Strict.
    case scaleToFit
    /// Geometry mode Native: every pixel of the display.
    case native
}

/// Local presentation choice.
public enum ViewMode: String, Sendable, Codable, CaseIterable {
    case fit, followPointer
}

/// The resolved presentation. Derived from View and layout; never persisted.
public enum PresentationMode: Equatable, Sendable {
    case fit(zoom: CGFloat, pan: CGPoint)
    /// Zoomed on the pointer (`PictureFit.centredZoom`).
    case follow(zoom: CGFloat)
    /// The Duo cover: one Mac point per phone point, opened at the dialog spot.
    case coverDialog(origin: CGPoint, vertical: Bool)

    /// Follow Pointer's zoom: half the Mac screen's width and height in the frame (Duo's `PictureFit.centredZoom`).
    public static let followZoom: CGFloat = 2

    /// The presentation a View gets in a layout. The cover ignores View: it always opens on the dialog spot.
    public static func resolve(view: ViewMode, layout: ClientLayout, coverOrigin: CGPoint = .zero) -> PresentationMode {
        if layout.isCover { return .coverDialog(origin: coverOrigin, vertical: true) }
        switch view {
        case .fit: return .fit(zoom: 1, pan: .zero)
        case .followPointer: return .follow(zoom: followZoom)
        }
    }
}

/// A geometry request: HELLO_OK geometry before the handshake, RESIZE after it.
public struct GeometryRequest: Equatable, Sendable, Hashable {
    /// Glass Act's `GeometryMode` values (HELLO_OK geoMode), without a GlassActWire import.
    public enum Mode {
        public static let none: UInt8 = 0
        public static let clientResolution: UInt8 = 1
        public static let scale: UInt8 = 2
        public static let native: UInt8 = 3
        public static let virtualDisplay: UInt8 = 4
    }

    public var mode: UInt8
    public var w: Int
    public var h: Int
    public var scale: Int

    public init(mode: UInt8, w: Int, h: Int, scale: Int) {
        self.mode = mode
        self.w = w
        self.h = h
        self.scale = scale
    }

    /// RESIZE (0x0D) carries Client Resolution, Scale and Virtual Display only; Native rides HELLO_OK alone, so a
    /// switch to Native mid-session needs a reconnect.
    public var canResizeLive: Bool {
        mode == Mode.clientResolution || mode == Mode.scale || mode == Mode.virtualDisplay
    }

    /// Duo's standard request: Scale at 1920 × 1080 @1.
    public static let standardScale = GeometryRequest(mode: Mode.scale, w: 1920, h: 1080, scale: 1)
    /// Native (the size fields are not used by the Host; Duo sends the same 1920 × 1080 @1).
    public static let native = GeometryRequest(mode: Mode.native, w: 1920, h: 1080, scale: 1)
}

/// The Aa stepper's values (UI blueprint §10): device points per Mac point. No "Off" detent: off is 1×.
public enum AaScale {
    public static let detents: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5]
    public static let padDefault = 1.0
    public static let duoInnerDefault = 0.75
    /// The debounce after the last detent before a request goes out.
    public static let debounce: Double = 0.4

    /// The nearest detent (1× for anything not finite or not positive).
    public static func snapped(_ aa: Double) -> Double {
        guard aa.isFinite, aa > 0 else { return 1.0 }
        return detents.min(by: { abs($0 - aa) < abs($1 - aa) }) ?? 1.0
    }

    /// One step up (+1) or down (−1) from `aa`, stopping at the ends.
    public static func step(from aa: Double, by delta: Int) -> Double {
        let i = detents.firstIndex(of: snapped(aa)) ?? 2
        return detents[min(detents.count - 1, max(0, i + delta))]
    }

    /// The default for a layout: 0.75 on the Duo's inner screen, 1 elsewhere.
    public static func defaultValue(for layout: ClientLayout) -> Double {
        layout.isDuoInner || layout.isCover ? duoInnerDefault : padDefault
    }
}

/// Which Source × View pairs are allowed, the defaults, and how one choice moves the other (UI blueprint §7.2).
public enum SourceViewRules {
    /// Follow Pointer on `.fitted` is not allowed: the virtual display already fits the pane.
    public static func isAllowed(source: SourceSelection, view: ViewMode) -> Bool {
        !(source.isFitted && view == .followPointer)
    }

    /// The pair with any disallowed combination resolved (Follow Pointer wins and the Source moves to Scale).
    public static func normalized(source: SourceSelection, view: ViewMode) -> SourceSelection {
        isAllowed(source: source, view: view) ? source : .display(.physical(displayID: nil, sizing: .scaleToFit))
    }

    /// The user chose a View: the Source after it (Follow Pointer on `.fitted` → `.physical(nil, .scaleToFit)`).
    public static func choosingView(_ view: ViewMode, source: SourceSelection) -> SourceSelection {
        normalized(source: source, view: view)
    }

    /// The user picked a monitor: a virtual display mirrors every display, so `.fitted` (and a window) becomes that
    /// physical display at Scale; a physical source keeps its sizing.
    public static func pickingMonitor(_ displayID: UInt32, source: SourceSelection) -> SourceSelection {
        if case let .display(.physical(_, sizing)) = source {
            return .display(.physical(displayID: displayID, sizing: sizing))
        }
        return .display(.physical(displayID: displayID, sizing: .scaleToFit))
    }

    /// The monitor picker can take effect (Glass Act hides it for a virtual display and a single window).
    public static func monitorPickerAvailable(source: SourceSelection) -> Bool { source.isPhysical }

    /// Aa is live only for Fit to Screen on a Host that can make a virtual display.
    public static func aaEnabled(source: SourceSelection, hostSupportsVirtualDisplay: Bool) -> Bool {
        source.isFitted && hostSupportsVirtualDisplay
    }

    /// Aa with per-window Aa (extras blueprint §4.6): Fit to Screen on a Host that can make a virtual display, or a
    /// picked window (`.window(id: some)`) on a Host whose `EXT_HELLO` has `.windowAa` and whose `WINDOW_AA_CAPS` has
    /// `.accessibility` (`hostSupportsWindowAa` is both together). A window still being picked has nothing to size.
    public static func aaEnabled(source: SourceSelection, hostSupportsVirtualDisplay: Bool,
                                 hostSupportsWindowAa: Bool) -> Bool {
        if aaEnabled(source: source, hostSupportsVirtualDisplay: hostSupportsVirtualDisplay) { return true }
        if case .window(id: .some) = source { return hostSupportsWindowAa }
        return false
    }

    /// Trackpad edge-crossing to another of the Mac's screens (extras blueprint §3.2): only while one physical
    /// display is shown (a virtual display mirrors them all; a window has no neighbours), and never on the Duo's
    /// cover screen, whose picture is a fixed spot of the Mac's screen.
    public static func edgeCrossingAvailable(source: SourceSelection, layout: ClientLayout) -> Bool {
        source.isPhysical && !layout.isCover
    }

    /// The first-run Source and View for a layout: Fit to Screen on the iPad and the Duo; Scale with Follow Pointer
    /// on a regular iPhone.
    public static func defaults(for layout: ClientLayout) -> (source: SourceSelection, view: ViewMode) {
        if layout.isPhone {
            return (.display(.physical(displayID: nil, sizing: .scaleToFit)), .followPointer)
        }
        return (.display(.fitted(aa: AaScale.defaultValue(for: layout))), .fit)
    }
}

/// The geometry to ask the Host for. Nil means send nothing: the cover screen's freeze, a single window (its own
/// pixels, nothing to negotiate), or a pane not measured yet.
public enum GeometryPolicy {
    public static let minVirtualWidth = 320
    public static let minVirtualHeight = 200
    /// The Host's virtual display allows 8192 ÷ scale per side; the scale is always 2.
    public static let maxVirtualSide = 4096
    public static let virtualScale = 2

    /// Every geometry mode the Viewer may send. Client Resolution is never sent (it switches the physical display's
    /// own mode). In Strict Lossless, Scale is out too (a deliberate downscale, engine blueprint §4c).
    public static func allowedModes(strictLossless: Bool) -> Set<UInt8> {
        strictLossless
            ? [GeometryRequest.Mode.native, GeometryRequest.Mode.virtualDisplay]
            : [GeometryRequest.Mode.scale, GeometryRequest.Mode.native, GeometryRequest.Mode.virtualDisplay]
    }

    public static func request(source: SourceSelection, view: ViewMode, pane: CGSize, layout: ClientLayout,
                               strictLossless: Bool = false) -> GeometryRequest? {
        // Folding moves the window to the 466 × 678 cover; asking for that would rebuild the Mac's desktop.
        if layout.isCover { return nil }
        switch SourceViewRules.normalized(source: source, view: view) {
        case .window:
            return nil
        case let .display(.fitted(aa)):
            return fitted(pane: pane, aa: aa)
        case let .display(.physical(_, sizing)):
            if sizing == .native || strictLossless { return .native }
            return .standardScale
        }
    }

    /// `pane ÷ aa` points at a constant scale 2, so each Aa step is an in-place virtual-display resize on the Mac.
    public static func fitted(pane: CGSize, aa: Double) -> GeometryRequest? {
        guard pane.width.isFinite, pane.height.isFinite, pane.width > 0, pane.height > 0 else { return nil }
        let a = aa.isFinite && aa > 0 ? aa : 1.0
        let w = clamp((Double(pane.width) / a).rounded(), minVirtualWidth, maxVirtualSide)
        let h = clamp((Double(pane.height) / a).rounded(), minVirtualHeight, maxVirtualSide)
        return GeometryRequest(mode: GeometryRequest.Mode.virtualDisplay, w: w, h: h, scale: virtualScale)
    }

    /// Clamped while still a Double, so no pane size can trap the Int conversion.
    private static func clamp(_ v: Double, _ lo: Int, _ hi: Int) -> Int { Int(min(Double(hi), max(Double(lo), v))) }
}
