// DarkoEngine — Compressed mode's video bitrate ceiling, as a decorator on Glass Act's encoder seam
// (engine blueprint §4e). No engine edit: the Host app's encoder factory passes every encoder through
// `DarkoHostSession.wrapEncoder`, which returns one of these.

#if os(macOS)
public import GlassActCore

/// Any `VideoRegionEncoder`, with the engine's bitrate cap clamped to a ceiling.
///
/// While `ceilingBitsPerSecond` is set, `setBitrateCap(c)` reaches the wrapped encoder as
/// `min(c ?? .max, ceiling)`; while it is nil, the engine's cap passes as it is. Every other call is forwarded
/// unchanged (each one is a protocol requirement, so the wrapped encoder's own implementations run, not the
/// protocol's defaults), and the engine's rate controller, quality loop and pacing see the encoder they made.
///
/// Engine queue only, like every `VideoRegionEncoder` (the seam's threading contract). The session changes the
/// ceiling live when a `FIDELITY_SET` arrives; the new cap reaches a running encoder at once.
public final class BitrateCeilingEncoder: VideoRegionEncoder {
    /// The encoder every call goes to.
    public let inner: any VideoRegionEncoder

    /// The ceiling in bits per second (Compressed mode's `maxVideoKbps × 1000`); nil: none.
    public var ceilingBitsPerSecond: Int? {
        didSet {
            // A running encoder, or one given a cap already (lifting the ceiling must lift the clamp it applied).
            guard ceilingBitsPerSecond != oldValue, started || pushed else { return }
            push()
        }
    }

    /// The engine's last `setBitrateCap` argument (nil: none asked for, or "no cap").
    public private(set) var requestedCap: Int?
    /// What the wrapped encoder was last given (`clamp(requestedCap, ceiling)`).
    public private(set) var appliedCap: Int?
    private var started = false
    private var pushed = false

    public init(wrapping inner: any VideoRegionEncoder, ceilingBitsPerSecond: Int? = nil) {
        self.inner = inner
        self.ceilingBitsPerSecond = ceilingBitsPerSecond
    }

    /// `min(requested ?? .max, ceiling)` with a ceiling (at least 1 bit/s), the request as it is without one.
    public static func clamp(requested: Int?, ceiling: Int?) -> Int? {
        guard let ceiling else { return requested }
        return min(requested ?? .max, max(ceiling, 1))
    }

    private func push() {
        let cap = Self.clamp(requested: requestedCap, ceiling: ceilingBitsPerSecond)
        appliedCap = cap
        pushed = true
        inner.setBitrateCap(cap)
    }

    // MARK: VideoRegionEncoder

    public var codecID: UInt8 { inner.codecID }

    public func start(width: Int, height: Int,
                      onFrame: @escaping (_ data: [UInt8], _ sync: Bool, _ config: [UInt8]?) -> Void) -> Bool {
        let ok = inner.start(width: width, height: height, onFrame: onFrame)
        started = ok
        // The engine may never ask for a cap (a fast link): the ceiling holds from the region's first frame.
        if ok, ceilingBitsPerSecond != nil { push() }
        return ok
    }

    /// Glass Act Wave 7.4B: a generation skip's replacement starts without holding the engine's queue. The wrapped
    /// encoder's answer settles this one's state (as `start` does) before the engine hears it; until then the
    /// engine — and so this wrapper — leaves the encoder alone (a ceiling set meanwhile is pushed at the answer).
    public func startAsync(width: Int, height: Int,
                           onFrame: @escaping (_ data: [UInt8], _ sync: Bool, _ config: [UInt8]?) -> Void,
                           completion: @escaping (_ started: Bool) -> Void) {
        inner.startAsync(width: width, height: height, onFrame: onFrame) { [self] ok in
            started = ok
            if ok, ceilingBitsPerSecond != nil { push() }
            completion(ok)
        }
    }

    public func encode(bgra: UnsafeRawBufferPointer, forceSync: Bool, timeUS: UInt64) {
        inner.encode(bgra: bgra, forceSync: forceSync, timeUS: timeUS)
    }

    public func encode(bgra: UnsafeRawBufferPointer, forceSync: Bool, timeUS: UInt64,
                       changed: UnsafeBufferPointer<UInt8>?) {
        inner.encode(bgra: bgra, forceSync: forceSync, timeUS: timeUS, changed: changed)
    }

    public func setQualityLevel(_ level: Int) { inner.setQualityLevel(level) }

    public func setBitrateCap(_ bitsPerSecond: Int?) {
        requestedCap = bitsPerSecond
        push()
    }

    public func setMaxFrameQP(_ qp: Int?) { inner.setMaxFrameQP(qp) }

    public func setSmoothMotion(_ on: Bool) { inner.setSmoothMotion(on) }

    public func setReducedFrames(_ allowed: Bool) { inner.setReducedFrames(allowed) }

    /// Glass Act Wave 7.5: the region's HEVC 4:4:4 request, and whether the wrapped encoder took it (the protocol's
    /// defaults would leave every region 4:2:0).
    public func setChroma444(_ wanted: Bool) { inner.setChroma444(wanted) }

    public var chroma444Active: Bool { inner.chroma444Active }

    /// Glass Act Wave 7.4: the encoder's own base-bitrate ceiling (the LAN headroom unlock's 80 Mbit/s), not the
    /// link cap this wrapper clamps — Compressed mode's ceiling still bounds what the encoder is given.
    public func setBitrateCeiling(_ bitsPerSecond: Int?) { inner.setBitrateCeiling(bitsPerSecond) }

    public var maxPendingFrames: Int { inner.maxPendingFrames }

    /// Glass Act Wave 7.4B: whether a generation skip may start a second encoder beside this one. Glass Act's AV1
    /// can't (its start takes the process's one encoder over), and the protocol's default (yes) would let the skip
    /// leave a Compressed-mode AV1 region without video.
    public var supportsConcurrentReplacement: Bool { inner.supportsConcurrentReplacement }

    /// Glass Act's stamp-gap cap (`HostEngine.videoPTSGapCapUS` on a link with room; Wave 10A's thin-link motion
    /// relief). Not forwarded before Wave 10A: the protocol's default dropped it, so a Darko Host's HEVC never got
    /// the cap and a frame after a run of gate skips spent the whole run's bits.
    public func setPTSGapCap(_ us: UInt64?) { inner.setPTSGapCap(us) }

    /// Glass Act Wave 10A: the motion scale, set before `start` (the protocol's default would code every region at
    /// full size), and the scale the wrapped encoder took.
    public func setMotionScale(_ percent: Int) { inner.setMotionScale(percent) }

    public var motionScalePercent: Int { inner.motionScalePercent }

    /// Glass Act Wave 10B, session reuse (`HostEngine.videoSessionReuse`): whether the wrapped encoder can keep its
    /// session for the next region, and its park and restart (the protocol's defaults would never reuse one). A
    /// restarted stream is a new stream to this wrapper too: the engine sets its cap again, and Compressed mode's
    /// ceiling holds from its first frame, as after `start`.
    public var canReuseSession: Bool { inner.canReuseSession }

    public func parkStream() { inner.parkStream() }

    public func restartStream(onFrame: @escaping (_ data: [UInt8], _ sync: Bool, _ config: [UInt8]?) -> Void) -> Bool {
        let ok = inner.restartStream(onFrame: onFrame)
        started = ok
        requestedCap = nil
        if ok, ceilingBitsPerSecond != nil { push() }
        return ok
    }

    public func stop() {
        started = false
        inner.stop()
    }
}
#endif
