// 3-Mode Fidelity (engine blueprint §4, UI blueprint §11). The modes, the Compressed parameters, what the Host
// reports back, and what a Viewer does instead when the Host is a stock Glass Act Host (no `DarkoWire.capsBit`).

/// The user's picture-fidelity choice. Raw values are the `FIDELITY_SET.mode` / `FIDELITY_STATE.mode` bytes.
public enum FidelityMode: UInt8, Codable, Sendable, CaseIterable {
    /// Glass Act's own behaviour: lossless tiles, HEVC/AV1 overlay for motion, a q90 first paint.
    case hybridAuto = 0
    /// Every presented pixel is exact (relative to the 8-bit sRGB capture): no video, no lossy first paint, no
    /// capture halving.
    case strictLossless = 1
    /// Data Saver: the preset for metered or slow links (a phone hotspot, a train's Wi-Fi). Capped video and tile
    /// rates and a smaller capture (`CompressedParams.default`): far fewer bytes, motion smoother than sharp, never
    /// exact. Shown as "Compressed"; the wire value and the knobs (`FidelityKnobs`) are unchanged.
    case compressed = 2

    public static let `default`: FidelityMode = .hybridAuto

    public var title: String {
        switch self {
        case .hybridAuto: "Hybrid (Auto)"
        case .strictLossless: "Strict Lossless"
        case .compressed: "Compressed"
        }
    }
}

/// The Compressed mode's knobs (`FIDELITY_SET` fields). Zeros mean automatic (no cap of ours) and a capture scale
/// of 0 or 100 means native: both stay valid, in `init` and on the wire. Compressed starts from `default`, the
/// weak-link ceilings, not from `automatic`, which caps nothing. Preset numbers must come from `glassact-bench`
/// measurements before they ship (engine blueprint §4e).
public struct CompressedParams: Equatable, Sendable, Codable {
    /// Video bitrate ceiling, kbit/s; 0 = the Host's own controller decides.
    public var maxVideoKbps: UInt32
    /// Tile budget, kbit/s; 0 = the Host's own setting.
    public var maxTileKbps: UInt32
    /// Capture scale, percent: 0 or 100 = native, 50–99 = scaled. Kept raw on the wire; see `effectiveCaptureScalePct`.
    public var captureScalePct: UInt8
    /// Delay the lossless settle while video is live (the H6 quiet-floor hook).
    public var holdVideo: Bool

    public init(maxVideoKbps: UInt32 = 0, maxTileKbps: UInt32 = 0, captureScalePct: UInt8 = 0,
                holdVideo: Bool = false) {
        self.maxVideoKbps = maxVideoKbps
        self.maxTileKbps = maxTileKbps
        self.captureScalePct = captureScalePct
        self.holdVideo = holdVideo
    }

    /// Every knob automatic (all zeros): what the other modes send. For Compressed it caps nothing at all.
    public static let automatic = CompressedParams()

    /// Compressed's weak-link ceilings: 3.5 Mbit/s of video, 1.5 Mbit/s of tiles, a 75 % capture (the caps the
    /// engines fill in for a zero: `DarkoViewerSession` / `DarkoHostSession.compressedDefaults`), and the lossless
    /// settle held while video is live.
    public static let `default` = CompressedParams(maxVideoKbps: 3500, maxTileKbps: 1500, captureScalePct: 75,
                                                   holdVideo: true)

    public static let minCaptureScalePct: UInt8 = 50

    /// The scale the Host applies: 100 for 0 or anything ≥ 100, otherwise at least 50.
    public var effectiveCaptureScalePct: UInt8 {
        if captureScalePct == 0 || captureScalePct >= 100 { return 100 }
        return max(Self.minCaptureScalePct, captureScalePct)
    }

    /// nil when the capture stays native (the value `HostControls.setCaptureScale` takes).
    public var captureScaleRequest: Int? {
        let pct = effectiveCaptureScalePct
        return pct == 100 ? nil : Int(pct)
    }

    /// The tile budget to apply: the stricter of the Host's own setting and this cap (nil: no limit at all).
    public func tileBudgetKbps(hostSettingKbps: UInt32?) -> UInt32? {
        switch (hostSettingKbps, maxTileKbps) {
        case (nil, 0): nil
        case let (host?, 0): host
        case let (nil, cap): cap
        case let (host?, cap): min(host, cap)
        }
    }
}

/// `FIDELITY_STATE.status`.
public enum FidelityStatus: UInt8, Sendable, Codable, CaseIterable {
    case applied = 0
    /// The Host can't apply it right now (for example mid-rebuild); it keeps trying.
    case notNow = 1
    /// Some knobs applied, some not.
    case partial = 2
}

/// `0x03 FIDELITY_STATE` (Host → Viewer), sent on change and on exact↔inexact transitions (debounced 250 ms).
public struct FidelityState: Equatable, Sendable {
    public var mode: FidelityMode
    public var status: FidelityStatus
    /// No video region, no pending repaint, no open batch, no keyframe in flight; capture native and not halved.
    public var exact: Bool
    public var captureWidth: UInt16
    public var captureHeight: UInt16
    /// The Host's capture-halving rung is engaged.
    public var rungHalved: Bool
    /// A video overlay region is live.
    public var videoActive: Bool

    public init(mode: FidelityMode, status: FidelityStatus = .applied, exact: Bool, captureWidth: UInt16,
                captureHeight: UInt16, rungHalved: Bool = false, videoActive: Bool = false) {
        self.mode = mode
        self.status = status
        self.exact = exact
        self.captureWidth = captureWidth
        self.captureHeight = captureHeight
        self.rungHalved = rungHalved
        self.videoActive = videoActive
    }
}

/// The Host-side knob map for a mode (engine blueprint §4, "Mode to knob map"). Pure, so both the Host bridge and
/// the tests read the same table.
public struct HostFidelityKnobs: Equatable, Sendable {
    public var videoSuppressed: Bool
    public var lossyFirstPaintEnabled: Bool
    public var allowsAutoScale: Bool
    /// Restore a halved or scaled capture to native when the mode is applied.
    public var restoresNativeCapture: Bool
    public var overlayHandoff: Bool
    /// Video encoder ceiling (kbit/s); nil = none.
    public var encoderCeilingKbps: UInt32?
    /// Tile cap (kbit/s) to combine with the Host setting; nil = the Host setting alone.
    public var tileCapKbps: UInt32?
    /// Capture scale percent to apply; nil = native.
    public var captureScalePct: Int?
    public var holdVideo: Bool

    public static func knobs(for set: DarkoFidelitySet) -> HostFidelityKnobs {
        switch set.mode {
        case .hybridAuto:
            HostFidelityKnobs(videoSuppressed: false, lossyFirstPaintEnabled: true, allowsAutoScale: true,
                              restoresNativeCapture: false, overlayHandoff: true, encoderCeilingKbps: nil,
                              tileCapKbps: nil, captureScalePct: nil, holdVideo: false)
        case .strictLossless:
            HostFidelityKnobs(videoSuppressed: true, lossyFirstPaintEnabled: false, allowsAutoScale: false,
                              restoresNativeCapture: true, overlayHandoff: true, encoderCeilingKbps: nil,
                              tileCapKbps: nil, captureScalePct: nil, holdVideo: false)
        case .compressed:
            HostFidelityKnobs(videoSuppressed: false, lossyFirstPaintEnabled: true, allowsAutoScale: true,
                              restoresNativeCapture: false, overlayHandoff: false,
                              encoderCeilingKbps: set.params.maxVideoKbps == 0 ? nil : set.params.maxVideoKbps,
                              tileCapKbps: set.params.maxTileKbps == 0 ? nil : set.params.maxTileKbps,
                              captureScalePct: set.params.captureScaleRequest, holdVideo: set.params.holdVideo)
        }
    }
}

/// What a Viewer does for a mode when the Host is a stock Glass Act Host (UI blueprint §11, engine blueprint §6).
/// Nothing here is enforced by the Host, so Strict is "best effort".
public struct StockHostFallback: Equatable, Sendable {
    /// Glass Act `QualityFloor` values (kept here so DarkoCore needs no GlassActWire import).
    public enum QualityFloor {
        public static let automatic: UInt8 = 0
        public static let high: UInt8 = 1
    }

    /// Glass Act `setQualityPrefs(motionPreference:)` values.
    public enum MotionPreference {
        public static let automatic = 0
        public static let preferSharpness = 1
        public static let preferSmoothMotion = 2
    }

    /// `ViewerController.setQualityPrefs(floor:motionPreference:)` arguments (sets the initial QUALITY policy, so
    /// call it before `start()`).
    public var qualityFloor: UInt8
    public var motionPreference: Int
    /// false: dial with `ViewerVideoDecoders(caps: 0, decoder: { _ in nil })`, so the Host offers no video.
    public var offersVideo: Bool
    /// Opt in to AV1 decoding at dial time, if the device can.
    public var prefersAV1: Bool
    /// Keep the picture hidden until the first lossless keyframe has applied (`stats.keyframesApplied ≥ 1`), so the
    /// stock Host's q90 first paint is never shown.
    public var hidesPictureUntilFirstKeyframe: Bool
    /// The mode's badge, when it isn't what the user asked for exactly.
    public var badge: String?
}

/// How a Viewer applies a fidelity mode: through `FIDELITY_SET` on a darko Host, or with the stock fallback.
public enum FidelityApplication: Equatable, Sendable {
    case darko(DarkoFidelitySet)
    case stock(StockHostFallback)
}

public enum StockHostFallbackPolicy {
    public static let bestEffortLosslessBadge = "Lossless (best effort, host doesn’t enforce)"

    /// The stock-host fallback for `mode`.
    public static func fallback(for mode: FidelityMode, av1Available: Bool = false) -> StockHostFallback {
        switch mode {
        case .hybridAuto:
            StockHostFallback(qualityFloor: StockHostFallback.QualityFloor.automatic,
                              motionPreference: StockHostFallback.MotionPreference.automatic, offersVideo: true,
                              prefersAV1: false, hidesPictureUntilFirstKeyframe: false, badge: nil)
        case .strictLossless:
            StockHostFallback(qualityFloor: StockHostFallback.QualityFloor.high,
                              motionPreference: StockHostFallback.MotionPreference.preferSharpness,
                              offersVideo: false, prefersAV1: false, hidesPictureUntilFirstKeyframe: true,
                              badge: bestEffortLosslessBadge)
        case .compressed:
            StockHostFallback(qualityFloor: StockHostFallback.QualityFloor.automatic,
                              motionPreference: StockHostFallback.MotionPreference.preferSmoothMotion,
                              offersVideo: true, prefersAV1: av1Available, hidesPictureUntilFirstKeyframe: false,
                              badge: nil)
        }
    }

    /// The whole decision: `FIDELITY_SET` when the Host advertises `DarkoWire.capsBit`, otherwise the fallback.
    /// Compressed with no parameters given caps at `CompressedParams.default`.
    public static func application(for mode: FidelityMode, params: CompressedParams = .default, hostCaps: UInt32,
                                   av1Available: Bool = false) -> FidelityApplication {
        if DarkoWire.hostSupportsExtensions(caps: hostCaps) {
            return .darko(DarkoFidelitySet(mode: mode, params: mode == .compressed ? params : .automatic))
        }
        return .stock(fallback(for: mode, av1Available: av1Available))
    }

    /// On a stock Host, the video decoders (and AV1 opt-in) are fixed when the Viewer dials, so a switch between
    /// these modes only takes effect on reconnect. A darko Host switches live.
    public static func stockSwitchNeedsReconnect(from old: FidelityMode, to new: FidelityMode,
                                                 av1Available: Bool = false) -> Bool {
        let a = fallback(for: old, av1Available: av1Available), b = fallback(for: new, av1Available: av1Available)
        return a.offersVideo != b.offersVideo || a.prefersAV1 != b.prefersAV1
    }
}
