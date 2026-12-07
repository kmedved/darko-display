import Foundation
import Testing
import CoreGraphics
import GlassActWire
import GlassActCore
import GlassActTransport
import DarkoCore
import DarkoAudioWire
import DarkoAudioHost
import DarkoHostEngine
import DarkoViewerEngine

/// DarkoHostSession and DarkoViewerSession over a real HostEngine / ViewerEngine pair on an in-memory link (the
/// engines on a serial queue, as the apps' encode and apply queues; the sessions' main-actor halves on main).
@Suite(.serialized)
@MainActor
struct DarkoEngineTests {
    static let side = 512

    /// A Host session (test options), configured on `pair`'s first engine before its start, as the Host app's
    /// `HostSessionExtension.configure` does.
    private func hostSession(for pair: DarkoPair, stream: TestDarkoStream, scales: ScaleRequests? = nil,
                             makeAudioSource: DarkoHostSession.AudioSourceMaker? = nil,
                             captureIsReduced: DarkoHostSession.CaptureReductionLookup? = nil) -> DarkoHostSession {
        let session = DarkoHostSession(encodeQueue: pair.queue, options: .forTests, makeAudioSource: makeAudioSource,
                                       captureIsReduced: captureIsReduced)
        session.sessionBegan(darkoStream: stream, peer: DarkoPeer())
        pair.queue.sync {
            session.configure(engine: pair.host, darkoStream: stream) { pct in scales?.requests.append(pct) }
        }
        return session
    }

    // MARK: 1

    /// Strict Lossless asked for at the handshake: EXT_HELLO, FIDELITY_SET and AUDIO_SET reach the Host ahead of
    /// HELLO_OK, so even with video negotiated the first picture is the lossless keyframe (no q90 paint, no video
    /// cold start); the Host then reports the picture exact.
    @Test func negotiation_strictLosslessBeforeHelloOK() async {
        let queue = DispatchQueue(label: "test.engine.negotiation")
        let box = HostSessionBox()
        let pair = queue.sync {
            DarkoPair(queue: queue, width: 320, height: 320, video: true) { box.session?.wrapEncoder($0) ?? $0 }
        }
        let stream = TestDarkoStream()
        let host = hostSession(for: pair, stream: stream)
        box.session = host
        let viewer = DarkoViewerSession(fidelityMode: .strictLossless, audioEnabled: false,
                                        playback: RecordingPlayback())
        viewer.attach(engine: pair.viewer, queue: queue)
        queue.sync { pair.start() }

        let (helloOK, extHello, fidelitySet, audioSet) = queue.sync {
            (pair.helloOKIndex, pair.indexOfDarkoSub(DarkoWire.Sub.extHello),
             pair.indexOfDarkoSub(DarkoWire.Sub.fidelitySet), pair.indexOfDarkoSub(DarkoWire.Sub.audioSet))
        }
        #expect(helloOK != nil)
        #expect(extHello != nil && fidelitySet != nil && audioSet != nil)
        if let helloOK, let extHello, let fidelitySet, let audioSet {
            #expect(extHello < fidelitySet && fidelitySet < audioSet && audioSet < helloOK,
                    "EXT_HELLO, FIDELITY_SET, AUDIO_SET, then HELLO_OK")
        }
        #expect(queue.sync { pair.host.state } == .running)
        #expect(host.fidelity.mode == .strictLossless)
        #expect(host.viewerSpeaksDarko)
        #expect(host.viewerHello?.features == DarkoFeatures.all)
        #expect(queue.sync { pair.host.videoSuppressed && !pair.host.lossyFirstPaintEnabled })

        // The first picture: a gradient a lossy paint would get wrong.
        let stats = queue.sync {
            pair.frame.fillGradient()
            pair.encodeFrame()
            pair.run(untilUS: pair.now + 300_000)
            return (pair.host.stats, pair.viewer.stats)
        }
        #expect(stats.0.lossyFirstPaintsSent == 0)
        #expect(stats.0.videoRegionsFormed == 0)
        #expect(stats.0.videoColdStarts == 0)
        #expect(stats.1.lossyPaintsApplied == 0)
        #expect(stats.1.videoStarts == 0)
        #expect(stats.1.keyframesApplied == 1)
        #expect(queue.sync { pair.settle() })
        #expect(queue.sync { pair.canvasMatchesFrame() })

        let exact = await waitUntil(pair) { viewer.fidelityState?.exact == true }
        #expect(exact, "FIDELITY_STATE reports the settled picture exact")
        #expect(viewer.hostSupportsDarko)
        #expect(viewer.hostExtHello?.features == DarkoFeatures.all)
        #expect(viewer.activeFeatures == DarkoFeatures.all && host.activeFeatures == DarkoFeatures.all)
        #expect(viewer.hostExtHello?.codecs == [DarkoWire.Codec.aacELD])
        #expect(viewer.fidelityState?.mode == .strictLossless)
        #expect(viewer.fidelityState?.status == .applied)
        #expect(viewer.fidelityState?.videoActive == false)
        #expect(viewer.fidelityState?.captureWidth == 320)
        #expect(!viewer.isBestEffortStrictLossless)
        #expect(!viewer.shouldHidePictureUntilExactKeyframe)
        #expect(host.lastSentFidelityState?.exact == true)
        #expect(host.counters.malformedExtensions == 0)
        viewer.detach()
        host.sessionEnded()
    }

    // MARK: 2

    /// Live switches from the Viewer: Hybrid with a live region → Strict Lossless dissolves it at once and vetoes
    /// auto-scale; → Compressed applies its caps (tile rate limit, encoder ceiling on every encoder, quiet floor,
    /// no overlay handoff) and asks the Host for its capture scale.
    /// The Compressed-mode wrapper forwards every encoder call Glass Act's engine makes, the Wave 7 ones included:
    /// a call left to the protocol's default would be swallowed (Wave 7.5's 4:4:4 request, every region 4:2:0).
    @Test func theCeilingWrapperForwardsTheWave7EncoderCalls() {
        final class Probe: VideoRegionEncoder {
            let codecID = MockVideoEncoder.mockCodecID
            var chroma444Asked: [Bool] = []
            func start(width: Int, height: Int,
                       onFrame: @escaping (_ data: [UInt8], _ sync: Bool, _ config: [UInt8]?) -> Void) -> Bool { true }
            func encode(bgra: UnsafeRawBufferPointer, forceSync: Bool, timeUS: UInt64) {}
            func stop() {}
            func setChroma444(_ wanted: Bool) { chroma444Asked.append(wanted) }
            var chroma444Active: Bool { chroma444Asked.last ?? false }
            var ceilings: [Int?] = []
            func setBitrateCeiling(_ bitsPerSecond: Int?) { ceilings.append(bitsPerSecond) }
            var caps: [Int?] = []
            func setBitrateCap(_ bitsPerSecond: Int?) { caps.append(bitsPerSecond) }
            var pendingStart: ((Bool) -> Void)?
            func startAsync(width: Int, height: Int,
                            onFrame: @escaping (_ data: [UInt8], _ sync: Bool, _ config: [UInt8]?) -> Void,
                            completion: @escaping (_ started: Bool) -> Void) { pendingStart = completion }
            var concurrent = true
            var supportsConcurrentReplacement: Bool { concurrent }
            var gapCaps: [UInt64?] = []
            func setPTSGapCap(_ us: UInt64?) { gapCaps.append(us) }
            var scale = 100
            func setMotionScale(_ percent: Int) { scale = percent }
            var motionScalePercent: Int { scale }
            var reusable = false, parks = 0, restarts = 0
            var canReuseSession: Bool { reusable }
            func parkStream() { parks += 1 }
            func restartStream(onFrame: @escaping (_ data: [UInt8], _ sync: Bool, _ config: [UInt8]?) -> Void) -> Bool {
                restarts += 1
                return reusable
            }
        }
        let probe = Probe()
        let wrapped = BitrateCeilingEncoder(wrapping: probe, ceilingBitsPerSecond: 3_000_000)
        wrapped.setChroma444(true)
        #expect(probe.chroma444Asked == [true] && wrapped.chroma444Active, "the 4:4:4 request reaches the encoder")
        wrapped.setChroma444(false)
        #expect(probe.chroma444Asked == [true, false] && !wrapped.chroma444Active)
        wrapped.setBitrateCeiling(80_000_000)
        wrapped.setBitrateCeiling(nil)
        #expect(probe.ceilings == [80_000_000, nil], "Wave 7.4's base-bitrate ceiling reaches the encoder")

        // Wave 7.4B: the replacement's start goes to the encoder's own async start (not the blocking `start`), and
        // the wrapper settles at its answer: started, and Compressed mode's ceiling pushed, before the engine hears.
        var answered: Bool?
        wrapped.startAsync(width: 64, height: 64, onFrame: { _, _, _ in }, completion: { answered = $0 })
        #expect(probe.pendingStart != nil && answered == nil, "forwarded, not started inline")
        #expect(probe.caps.isEmpty, "the encoder is left alone until it answers")
        wrapped.ceilingBitsPerSecond = 2_000_000 // a fidelity change meanwhile
        #expect(probe.caps.isEmpty)
        probe.pendingStart?(true)
        #expect(answered == true && probe.caps == [2_000_000], "started, the ceiling pushed at the answer")

        // Wave 7.4B: an encoder that can't run beside a replacement (Glass Act's AV1) says so through the wrapper,
        // or the skip would start one and take the region's encoder from it.
        #expect(wrapped.supportsConcurrentReplacement)
        probe.concurrent = false
        #expect(!wrapped.supportsConcurrentReplacement, "Glass Act's AV1 isn't replaced beside itself")

        // The stamp-gap cap (dropped by the protocol's default before Wave 10A) and Wave 10A's motion scale.
        wrapped.setPTSGapCap(70_000)
        wrapped.setPTSGapCap(nil)
        #expect(probe.gapCaps == [70_000, nil], "the stamp-gap cap reaches the encoder")
        wrapped.setMotionScale(50)
        #expect(probe.scale == 50 && wrapped.motionScalePercent == 50, "the motion scale reaches the encoder")

        // Wave 10B's session reuse: asked, parked and restarted through the wrapper (the protocol's defaults would
        // never reuse); a restarted stream gets Compressed mode's ceiling from its first frame, as a started one does.
        #expect(!wrapped.canReuseSession)
        probe.reusable = true
        #expect(wrapped.canReuseSession, "the encoder's answer")
        wrapped.parkStream()
        #expect(probe.parks == 1)
        let capsBefore = probe.caps.count
        #expect(wrapped.restartStream(onFrame: { _, _, _ in }))
        #expect(probe.restarts == 1 && probe.caps.count == capsBefore + 1 && probe.caps.last == 2_000_000,
                "restarted, the ceiling pushed")
    }

    @Test func liveSwitch_hybridToStrictAndCompressed() async {
        // The ceiling's clamp, alone.
        #expect(BitrateCeilingEncoder.clamp(requested: nil, ceiling: nil) == nil)
        #expect(BitrateCeilingEncoder.clamp(requested: 8_000_000, ceiling: nil) == 8_000_000)
        #expect(BitrateCeilingEncoder.clamp(requested: nil, ceiling: 2_500_000) == 2_500_000)
        #expect(BitrateCeilingEncoder.clamp(requested: 8_000_000, ceiling: 2_500_000) == 2_500_000)
        #expect(BitrateCeilingEncoder.clamp(requested: 1_000_000, ceiling: 2_500_000) == 1_000_000)
        let probe = RecordingEncoder()
        let clamped = BitrateCeilingEncoder(wrapping: probe, ceilingBitsPerSecond: nil)
        clamped.setBitrateCap(6_000_000)
        clamped.ceilingBitsPerSecond = 3_000_000
        clamped.setBitrateCap(nil)
        clamped.ceilingBitsPerSecond = nil
        #expect(probe.bitrateCaps == [6_000_000, 3_000_000, 3_000_000, nil])
        #expect(DarkoHostSession.rateLimit(base: .auto, tileCapKbps: 1000) == .capped(bytesPerSecond: 125_000))
        #expect(DarkoHostSession.rateLimit(base: .capped(bytesPerSecond: 50_000), tileCapKbps: 1000)
                == .capped(bytesPerSecond: 50_000))
        #expect(DarkoHostSession.rateLimit(base: .auto, tileCapKbps: nil) == .auto)

        let queue = DispatchQueue(label: "test.engine.live-switch")
        let box = HostSessionBox()
        let pair = queue.sync {
            DarkoPair(queue: queue, width: Self.side, height: Self.side, video: true) { box.session?.wrapEncoder($0) ?? $0 }
        }
        let scales = ScaleRequests()
        let stream = TestDarkoStream()
        let host = hostSession(for: pair, stream: stream, scales: scales)
        box.session = host
        let viewer = DarkoViewerSession(fidelityMode: .hybridAuto, audioEnabled: false, playback: RecordingPlayback())
        viewer.attach(engine: pair.viewer, queue: queue)
        var rng = SplitMix64(seed: 0xDA_E0)
        queue.sync {
            pair.start()
            pair.frame.fillRandom(&rng)
            pair.encodeFrame()
        }
        #expect(queue.sync { pair.settle(maxSimMS: 120_000) }, "cold start settles")
        #expect(host.allowsAutoScale(), "Hybrid lets the rung come down")

        // Hybrid: churn forms a region.
        queue.sync { pair.churn(&rng, ticks: 2) }
        let (regions, dissolvedBefore) = queue.sync {
            (pair.host.activeVideoRegionCount, pair.host.stats.videoRegionsDissolved)
        }
        #expect(regions == 1, "churn forms the region (hybrid)")
        #expect(host.liveCeilingEncoders(on: queue).count >= 1, "the region's encoder went through wrapEncoder")
        #expect(host.liveCeilingEncoders(on: queue).allSatisfy { $0.ceilingBitsPerSecond == nil })

        // → Strict Lossless.
        viewer.fidelityMode = .strictLossless
        let strictApplied = await waitUntil(pair, stepMS: 1) { host.fidelity.mode == .strictLossless }
        #expect(strictApplied)
        let afterStrict = queue.sync {
            (pair.host.activeVideoRegionCount, pair.host.stats.videoRegionsDissolved, pair.host.videoSuppressed,
             pair.host.lossyFirstPaintEnabled)
        }
        #expect(afterStrict.0 == 0, "the live region dissolves")
        #expect(afterStrict.1 == dissolvedBefore + 1)
        #expect(afterStrict.2 && !afterStrict.3)
        #expect(!host.allowsAutoScale(), "Strict vetoes the auto-scale rung")
        let strictState = await waitUntil(pair) { viewer.fidelityState?.mode == .strictLossless }
        #expect(strictState)
        let formedInStrict = queue.sync {
            let formed = pair.host.stats.videoRegionsFormed
            pair.churn(&rng, ticks: 20)
            return pair.host.stats.videoRegionsFormed - formed
        }
        #expect(formedInStrict == 0, "no region forms in Strict")
        #expect(queue.sync { pair.settle(maxSimMS: 120_000) })
        #expect(queue.sync { pair.canvasMatchesFrame() })
        #expect(scales.requests == [nil], "Strict asks once a session for native (a no-op on a native capture)")

        // → Compressed: 2.5 Mbit/s video, 1 Mbit/s tiles, 75 % capture, held video.
        viewer.compressedParams = CompressedParams(maxVideoKbps: 2500, maxTileKbps: 1000, captureScalePct: 75,
                                                   holdVideo: true)
        #expect(host.fidelity.mode == .strictLossless, "the parameters alone send nothing outside Compressed")
        viewer.fidelityMode = .compressed
        let compressedApplied = await waitUntil(pair, stepMS: 1) { host.fidelity.mode == .compressed }
        #expect(compressedApplied)
        #expect(host.fidelity.params.maxVideoKbps == 2500)
        let knobs = queue.sync {
            (pair.host.videoSuppressed, pair.host.lossyFirstPaintEnabled, pair.host.overlayHandoff,
             pair.host.regionQuietFloorTicks, pair.host.rateLimit)
        }
        #expect(!knobs.0 && knobs.1)
        #expect(knobs.2 == false, "Compressed keeps the lossy picture (no overlay handoff)")
        #expect(knobs.3 == DarkoHostSession.Options.forTests.holdVideoQuietFloorTicks)
        #expect(knobs.4 == .capped(bytesPerSecond: 125_000))
        #expect(host.encoderCeilingBitsPerSecond == 2_500_000)
        await drainMain()
        #expect(scales.requests == [nil, 75], "the Host is asked for the 75 % capture")
        #expect(host.isCaptureScaled)
        #expect(host.allowsAutoScale(), "Compressed allows the rung")

        // The next region's encoder carries the ceiling from its start.
        let encodersBefore = queue.sync { pair.encoders.made.count }
        let reformed = queue.sync {
            var ticks = 0
            while pair.host.activeVideoRegionCount == 0 && ticks < 60 {
                pair.churn(&rng, ticks: 1)
                ticks += 1
            }
            return pair.host.activeVideoRegionCount
        }
        #expect(reformed == 1, "churn forms a region in Compressed")
        let ceilings = host.liveCeilingEncoders(on: queue).map(\.ceilingBitsPerSecond)
        #expect(!ceilings.isEmpty && ceilings.allSatisfy { $0 == 2_500_000 })
        let newest = queue.sync { pair.encoders.made.count > encodersBefore ? pair.encoders.made.last : nil }
        #expect(newest != nil)
        if let caps = newest.map({ encoder in queue.sync { encoder.bitrateCaps } }) {
            #expect(!caps.isEmpty)
            #expect(caps.allSatisfy { ($0 ?? .max) <= 2_500_000 }, "no cap above the ceiling reaches the encoder")
        }
        let compressedState = await waitUntil(pair) {
            viewer.fidelityState?.mode == .compressed && viewer.fidelityState?.videoActive == true
        }
        #expect(compressedState)
        #expect(viewer.fidelityState?.exact == false, "a scaled capture with live video is not exact")

        // Back to Strict: the capture comes back to native.
        viewer.fidelityMode = .strictLossless
        let backToStrict = await waitUntil(pair) { scales.requests.count == 3 }
        #expect(backToStrict)
        #expect(scales.requests == [nil, 75, nil])
        #expect(!host.isCaptureScaled)
        #expect(host.counters.fidelitySetsApplied == 4)
        viewer.detach()
        host.sessionEnded()
    }

    /// Wave 10A: with a Viewer that shows reduced HEVC (`WireCaps.videoReducedHEVC`) and HEVC the codec, a live switch
    /// to Compressed scales the motion, not the capture: the engine's motion-scale ceiling takes the 75 %, the capture
    /// stays native (no engine rebuild, no new geometry), and leaving Compressed lifts the ceiling. Without the bit, or
    /// on a codec that doesn't take the ceiling (the mock's, as Glass Act's AV1), the capture is scaled as before.
    @Test(arguments: [(true, true), (false, true), (true, false)])
    func compressedScalesTheMotionNotTheCaptureWithTheViewersBit(_ c: (bit: Bool, hevc: Bool)) async {
        let queue = DispatchQueue(label: "test.engine.motion-scale")
        let box = HostSessionBox()
        let pair = queue.sync {
            DarkoPair(queue: queue, width: Self.side, height: Self.side, video: true,
                      viewerDecoders: c.hevc ? DarkoPair.hevcDecoders(reducedHEVC: c.bit)
                          : ViewerVideoDecoders(caps: WireCaps.bit(forVideoCodec: MockVideoEncoder.mockCodecID)
                                                | (c.bit ? WireCaps.videoReducedHEVC : 0)) { _ in MockVideoDecoder() },
                      hostCodecs: [c.hevc ? VideoCodec.hevc : MockVideoEncoder.mockCodecID]) {
                box.session?.wrapEncoder($0) ?? $0
            }
        }
        let scales = ScaleRequests()
        let host = hostSession(for: pair, stream: TestDarkoStream(), scales: scales)
        box.session = host
        let viewer = DarkoViewerSession(fidelityMode: .hybridAuto, audioEnabled: false, playback: RecordingPlayback())
        viewer.attach(engine: pair.viewer, queue: queue)
        var rng = SplitMix64(seed: 0x10A)
        queue.sync {
            pair.start()
            pair.frame.fillRandom(&rng)
            pair.encodeFrame()
        }
        #expect(queue.sync { pair.settle(maxSimMS: 120_000) })
        #expect(queue.sync { pair.host.motionScaleUsable } == (c.bit && c.hevc), "setup: \(c)")
        #expect(queue.sync { pair.host.motionScaleCeilingPercent } == nil, "Hybrid: no ceiling")

        viewer.compressedParams = CompressedParams(maxVideoKbps: 2500, maxTileKbps: 1000, captureScalePct: 75,
                                                   holdVideo: true)
        viewer.fidelityMode = .compressed
        let applied = await waitUntil(pair, stepMS: 1) { host.fidelity.mode == .compressed }
        #expect(applied)
        #expect(queue.sync { pair.host.motionScaleCeilingPercent } == (c.bit && c.hevc ? 75 : nil),
                "the ceiling only where it takes effect")
        await drainMain()
        if c.bit && c.hevc {
            #expect(!scales.requests.contains(75), "the capture stays native: \(scales.requests)")
            #expect(!host.isCaptureScaled)
        } else {
            #expect(scales.requests.contains(75), "no motion scale here: the capture is scaled, \(scales.requests)")
        }

        viewer.fidelityMode = .hybridAuto
        let back = await waitUntil(pair, stepMS: 1) { host.fidelity.mode == .hybridAuto }
        #expect(back)
        #expect(queue.sync { pair.host.motionScaleCeilingPercent } == nil, "Hybrid again: no ceiling")
        viewer.detach()
        host.sessionEnded()
    }

    /// Wave 10A: never both scales. A Viewer with the reduced-HEVC bit that also takes AV1 first (Glass Act's AV1
    /// preferred): the region's codec doesn't take the motion scale, so Compressed scales the capture and leaves the
    /// ceiling off (both would code the video at 75 % of a 75 % capture).
    @Test func compressedNeverScalesBothOnAMixedAV1Peer() async {
        let queue = DispatchQueue(label: "test.engine.mixed-av1")
        let box = HostSessionBox()
        let decoders = ViewerVideoDecoders(caps: WireCaps.videoHEVC | WireCaps.videoAV1GlassAct | WireCaps.videoReducedHEVC) { _ in
            DarkoPair.FlatDecoder()
        }
        let pair = queue.sync {
            DarkoPair(queue: queue, width: Self.side, height: Self.side, video: true, viewerDecoders: decoders,
                      hostCodecs: [VideoCodec.av1, VideoCodec.hevc], av1FromGlassAct: true) {
                box.session?.wrapEncoder($0) ?? $0
            }
        }
        let scales = ScaleRequests()
        let host = hostSession(for: pair, stream: TestDarkoStream(), scales: scales)
        box.session = host
        let viewer = DarkoViewerSession(fidelityMode: .hybridAuto, audioEnabled: false, playback: RecordingPlayback())
        viewer.attach(engine: pair.viewer, queue: queue)
        var rng = SplitMix64(seed: 0x10C)
        queue.sync {
            pair.start()
            pair.frame.fillRandom(&rng)
            pair.encodeFrame()
        }
        #expect(queue.sync { pair.settle(maxSimMS: 120_000) })
        #expect(queue.sync { pair.host.reducedHEVCNegotiated && !pair.host.motionScaleUsable }, "setup: AV1 first")
        viewer.compressedParams = CompressedParams(maxVideoKbps: 2500, maxTileKbps: 1000, captureScalePct: 75,
                                                   holdVideo: true)
        viewer.fidelityMode = .compressed
        let applied = await waitUntil(pair, stepMS: 1) { host.fidelity.mode == .compressed }
        #expect(applied)
        await drainMain()
        #expect(scales.requests.contains(75), "the capture is scaled: \(scales.requests)")
        #expect(queue.sync { pair.host.motionScaleCeilingPercent } == nil, "and the motion isn't, on top")
        viewer.detach()
        host.sessionEnded()
    }

    /// Wave 10A: a dial into Compressed — its `FIDELITY_SET` comes before HELLO_OK, so the Viewer's caps aren't known
    /// yet. The video and tile caps apply at once; whether the capture or only the motion is scaled waits for HELLO_OK:
    /// a capable Viewer's capture stays native (no rebuild at connect), a legacy one's is scaled as before.
    @Test(arguments: [true, false])
    func aDialIntoCompressedDecidesTheCaptureScaleAfterHello(_ capable: Bool) async {
        let queue = DispatchQueue(label: "test.engine.dial-compressed")
        let box = HostSessionBox()
        let pair = queue.sync {
            DarkoPair(queue: queue, width: Self.side, height: Self.side, video: true,
                      viewerDecoders: DarkoPair.hevcDecoders(reducedHEVC: capable), hostCodecs: [VideoCodec.hevc]) {
                box.session?.wrapEncoder($0) ?? $0
            }
        }
        let scales = ScaleRequests()
        let host = hostSession(for: pair, stream: TestDarkoStream(), scales: scales)
        box.session = host
        let viewer = DarkoViewerSession(fidelityMode: .compressed, audioEnabled: false, playback: RecordingPlayback())
        viewer.compressedParams = CompressedParams(maxVideoKbps: 2500, maxTileKbps: 1000, captureScalePct: 75,
                                                   holdVideo: true)
        viewer.attach(engine: pair.viewer, queue: queue)
        var rng = SplitMix64(seed: 0x10B)
        queue.sync {
            pair.start()
            pair.frame.fillRandom(&rng)
            pair.encodeFrame()
        }
        let applied = await waitUntil(pair, stepMS: 1) { host.fidelity.mode == .compressed }
        #expect(applied)
        #expect(host.encoderCeilingBitsPerSecond == 2_500_000, "the video cap at once")
        let decided = await waitUntil(pair) { host.counters.captureScaleRequests > 0 || queue.sync { pair.host.state == .running } }
        #expect(decided)
        // A few state polls after HELLO_OK.
        _ = await waitUntil(pair, timeout: 1) { false }
        await drainMain()
        #expect(queue.sync { pair.host.motionScaleCeilingPercent } == (capable ? 75 : nil), "never both scales")
        if capable {
            #expect(!scales.requests.contains(75), "capable: the capture stays native, \(scales.requests)")
            #expect(!host.isCaptureScaled)
        } else {
            #expect(scales.requests.contains(75), "legacy: the 75 % capture, \(scales.requests)")
        }
        viewer.detach()
        host.sessionEnded()
    }

    // MARK: 2b

    /// A reconnect within the Host's disconnect grace inherits the last session's halved capture: this session saw
    /// no rung come down (`rungHalved` false), yet Strict Lossless asks the Host for native once, and the picture is
    /// never reported exact while the Host says the capture is reduced, only once the engine rebuilt at native is.
    @Test func strictLossless_quickReconnect_restoresNativeAndNeverExactWhileReduced() async {
        let queue = DispatchQueue(label: "test.engine.quick-reconnect")
        let pair = queue.sync { DarkoPair(queue: queue, width: 320, height: 320, video: true) }
        let scales = ScaleRequests()
        let capture = HostCapture()
        capture.reduced = true   // the rung the last session left
        let stream = TestDarkoStream()
        let host = hostSession(for: pair, stream: stream, scales: scales, captureIsReduced: { capture.reduced })
        #expect(host.isCaptureScaled, "read at the session's start")
        let viewer = DarkoViewerSession(fidelityMode: .strictLossless, audioEnabled: false,
                                        playback: RecordingPlayback())
        viewer.attach(engine: pair.viewer, queue: queue)
        queue.sync {
            pair.start()
            pair.frame.fillGradient()
            pair.encodeFrame()
        }
        #expect(queue.sync { pair.settle() })
        #expect(queue.sync { pair.canvasMatchesFrame() }, "every tile painted, lossless")

        let asked = await waitUntil(pair) { scales.requests.count == 1 }
        #expect(asked)
        #expect(scales.requests == [nil], "native, once, though this session saw no rung")
        #expect(host.counters.captureScaleRequests == 1)
        let partial = await waitUntil(pair) { viewer.fidelityState?.status == .partial }
        #expect(partial, "Strict waits for its native capture")
        let wronglyExact = await waitUntil(pair, timeout: 1) { viewer.fidelityState?.exact == true }
        #expect(!wronglyExact, "never exact while the Host says the capture is reduced")
        #expect(host.lastSentFidelityState?.exact == false)
        #expect(host.lastSentFidelityState?.rungHalved == false)

        // The Host's rebuild at native: its engine is configured, and the capture read again.
        capture.reduced = false
        queue.sync { host.configure(engine: pair.host, darkoStream: stream) { pct in scales.requests.append(pct) } }
        let exact = await waitUntil(pair) { viewer.fidelityState?.exact == true }
        #expect(exact, "exact once the capture is native")
        #expect(viewer.fidelityState?.status == .applied)
        #expect(!host.isCaptureScaled)

        // Once a session: Strict again on a native capture asks for nothing more.
        viewer.fidelityMode = .hybridAuto
        let hybrid = await waitUntil(pair, stepMS: 1) { host.fidelity.mode == .hybridAuto }
        #expect(hybrid)
        viewer.fidelityMode = .strictLossless
        let strict = await waitUntil(pair, stepMS: 1) { host.fidelity.mode == .strictLossless }
        #expect(strict)
        await drainMain()
        #expect(scales.requests == [nil])
        viewer.detach()
        host.sessionEnded()
    }

    /// The peer behind a session: an agent's certificate or none at all gets no sound (fails closed); a Viewer's
    /// certificate is a Viewer.
    @Test func darkoPeer_failsClosedWithoutCertificate() {
        let none = DarkoPeer(peerCertificate: nil, address: "192.168.1.20:4433")
        #expect(none.isAgent, "no certificate: treated as an agent")
        #expect(!none.isLoopback)
        let agent = DarkoPeer(peerCertificate: QUICTransport.PeerCertificate(fingerprint: "aa",
                                                                             commonName: "glassact-agent"),
                              address: "127.0.0.1")
        #expect(agent.isAgent && agent.isLoopback)
        let viewer = DarkoPeer(peerCertificate: QUICTransport.PeerCertificate(fingerprint: "bb",
                                                                              commonName: "Glass Act Viewer"),
                               address: "10.0.0.5")
        #expect(!viewer.isAgent && !viewer.isLoopback)
        let decision = AudioSourcePolicy.decide(AudioSourceInputs(enabled: true, sharedDisplayID: 1,
                                                                  isAgentPeer: none.isAgent))
        #expect(decision.key == nil && !decision.hasSound, "no sound captured for a peer without a certificate")
    }

    // MARK: 3

    /// A stock Glass Act Host (no darko session, so no caps bit): the Viewer sends nothing of ours, applies the
    /// fallback (Strict is best effort, hidden until the first lossless keyframe, no video decoders on the next
    /// dial), and flags a live switch that needs a reconnect.
    @Test func stockHost_fallback() async {
        let queue = DispatchQueue(label: "test.engine.stock")
        let viewer = DarkoViewerSession(fidelityMode: .hybridAuto, audioEnabled: true, playback: RecordingPlayback())
        #expect(viewer.videoDecoders(base: DarkoPair.mockDecoders).caps == DarkoPair.mockDecoders.caps,
                "nothing known yet: the base decoders")
        let first = queue.sync { DarkoPair(queue: queue, width: 320, height: 240, video: true) }
        viewer.attach(engine: first.viewer, queue: queue)
        var rng = SplitMix64(seed: 0xDA_E3)
        queue.sync {
            first.start()
            first.frame.fillRandom(&rng)
            first.encodeFrame()
        }
        #expect(queue.sync { first.settle() })
        await drainMain()
        let hostSawDarko = queue.sync { first.darkoSubsToHost }
        #expect(hostSawDarko.isEmpty, "a stock Host gets no DARKO_EXT")
        #expect(viewer.extensionsSent == 0)
        #expect(viewer.hostCapsKnown)
        #expect(!viewer.hostSupportsDarko)
        #expect(viewer.lastHostSupportsDarko == false)
        #expect(viewer.stockFallback == StockHostFallbackPolicy.fallback(for: .hybridAuto))
        #expect(!viewer.isBestEffortStrictLossless)
        #expect(!viewer.needsReconnectForStockFallback)
        #expect(queue.sync { first.viewer.initialQualityPolicy == nil }, "Hybrid keeps the stock policy")

        // Live to Strict: best effort, and its no-video dial needs a reconnect.
        viewer.fidelityMode = .strictLossless
        #expect(viewer.isBestEffortStrictLossless)
        #expect(viewer.needsReconnectForStockFallback)
        #expect(viewer.stockFallback?.badge != nil)
        #expect(!viewer.shouldHidePictureUntilExactKeyframe, "a picture already on screen stays (dialed in Hybrid)")
        #expect(queue.sync { first.darkoSubsToHost }.isEmpty)
        #expect(viewer.videoDecoders(base: DarkoPair.mockDecoders, knownStockHost: true).caps == 0)

        // The reconnect: no video offered, the picture hidden until the first lossless keyframe.
        let decoders = viewer.videoDecoders(base: DarkoPair.mockDecoders)
        #expect(decoders.caps == 0, "the last Host was stock: no video decoders")
        viewer.detach()
        let second = queue.sync {
            DarkoPair(queue: queue, width: 320, height: 240, video: true, viewerDecoders: decoders)
        }
        viewer.attach(engine: second.viewer, queue: queue)
        queue.sync { second.start() }
        await drainMain()
        #expect(viewer.hostCapsKnown && !viewer.hostSupportsDarko)
        #expect(viewer.isBestEffortStrictLossless)
        #expect(!viewer.needsReconnectForStockFallback, "dialed for it")
        #expect(viewer.shouldHidePictureUntilExactKeyframe)
        let policy = queue.sync { second.viewer.initialQualityPolicy }
        #expect(policy?.floor == Int(StockHostFallback.QualityFloor.high))
        #expect(policy?.preferSharpness == true && policy?.preferSmoothness == false)
        let shown = await waitUntil(second, timeout: 0.3) { !viewer.shouldHidePictureUntilExactKeyframe }
        #expect(!shown, "nothing encoded yet, so still hidden")
        queue.sync {
            second.frame.fillGradient()
            second.encodeFrame()
        }
        let revealed = await waitUntil(second) { !viewer.shouldHidePictureUntilExactKeyframe }
        #expect(revealed, "the first lossless keyframe reveals the picture")
        let (video, kf) = queue.sync { (second.host.stats.videoColdStarts, second.viewer.stats.keyframesApplied) }
        #expect(video == 0 && kf >= 1)
        #expect(queue.sync { second.darkoSubsToHost }.isEmpty)
        #expect(viewer.extensionsSent == 0)

        // Back to Hybrid on this no-video dial: another reconnect.
        viewer.fidelityMode = .hybridAuto
        #expect(viewer.needsReconnectForStockFallback)
        #expect(!viewer.isBestEffortStrictLossless)
        viewer.detach()
        #expect(viewer.lastHostSupportsDarko == false)
    }

    // MARK: 4

    /// The Mac's sound end to end: AUDIO_SET at the handshake → the Host's pipeline (the test tone, AAC-ELD) →
    /// `AudioStreamSender` → the darko stream → the Viewer session's deframer → its output; AUDIO_STATE goes
    /// starting → capturing → off; after a stream reset the format goes again before any packets.
    @Test func audio_endToEndPipelineToDeframer() async throws {
        let queue = DispatchQueue(label: "test.engine.audio")
        let playback = RecordingPlayback()
        let viewer = DarkoViewerSession(fidelityMode: .hybridAuto, audioEnabled: true, playback: playback)
        var states: [DarkoAudioState] = []
        viewer.onAudioStateChange = { states.append($0) }
        let pair = queue.sync { DarkoPair(queue: queue, width: 320, height: 240, video: false) }
        let stream = TestDarkoStream { [weak viewer] data in
            viewer?.receiveDarkoStream(data, arrivalUS: HostClock.nowUS)
        }
        let made = MadeSources()
        let host = hostSession(for: pair, stream: stream) { key, decision, queue in
            made.keys.append(key)
            made.decisions.append(decision)
            guard key == .test else { return .failed("unexpected source") }
            return .source(SyntheticAudio(queue: queue, environment: [:], isolatedStarts: true),
                           line: "Audio: the test tone (test).")
        }
        viewer.attach(engine: pair.viewer, queue: queue)
        queue.sync { pair.start() }

        let capturing = await waitUntil(pair, timeout: 20) {
            viewer.audioState?.status == .capturing && stream.messages.filter(\.isPackets).count >= 10
        }
        #expect(capturing, "the tone reaches the stream and AUDIO_STATE says capturing")
        #expect(made.keys == [.test])
        #expect(made.decisions.allSatisfy { $0.key == .test && $0.status == .starting })
        #expect(states.first?.status == .starting)
        #expect(states.contains { $0.status == .capturing })
        #expect(viewer.audioState?.source == .test)
        #expect(host.audioState?.status == .capturing)

        // The stream: the format first, then packets of its epoch, in order, stamped with capture times.
        let messages = stream.messages
        let format = try #require(messages.first?.format, "AUDIO_FORMAT before any packets")
        #expect(format.codec == .aacELD)
        #expect(format.isPlayable)
        #expect(viewer.audioState?.epoch == format.epoch)
        let packets = messages.compactMap(\.packets)
        #expect(packets.allSatisfy { $0.epoch == format.epoch })
        #expect(zip(packets, packets.dropFirst()).allSatisfy { $0.seq < $1.seq }, "seq increases")
        #expect(zip(packets, packets.dropFirst()).allSatisfy { $0.captureUS <= $1.captureUS })
        let now = HostClock.nowUS
        #expect(packets.allSatisfy { $0.captureUS > 0 && $0.captureUS <= now && now - $0.captureUS < 60_000_000 },
                "capture times on the Host clock")
        #expect(packets.allSatisfy { !$0.packets.isEmpty })

        // The Viewer's end: the same messages, deframed on its audio queue.
        let received = await waitFor { viewer.streamCounters.packets >= packets.count }
        #expect(received)
        let counters = viewer.streamCounters
        #expect(counters.formats >= 1 && counters.malformed == 0 && counters.skippedUnknown == 0)
        #expect(playback.messages.first == .format(format))
        #expect(playback.events.first == .started)

        // A stream reset: the format goes again ahead of the next packets.
        let resendsBefore = host.audioSender?.counters.formatResends ?? -1
        stream.reset()
        viewer.darkoStreamDidReset()
        let resent = await waitFor { (host.audioSender?.counters.formatResends ?? 0) > resendsBefore }
        #expect(resent)
        let afterReset = await waitFor {
            let all = stream.messages
            guard let second = all.indices.dropFirst().first(where: { all[$0].format != nil }) else { return false }
            return all[second...].contains { $0.packets != nil }
        }
        #expect(afterReset, "a second AUDIO_FORMAT, then packets")
        let all = stream.messages
        if let second = all.indices.dropFirst().first(where: { all[$0].format != nil }) {
            #expect(all[second].format == format, "the same format, resent")
            #expect(all[second...].compactMap(\.packets).allSatisfy { $0.epoch == format.epoch })
        }
        #expect(viewer.streamCounters.resets == 1)

        // Off: the Host stops, and says so.
        viewer.audioEnabled = false
        let off = await waitUntil(pair) { viewer.audioState?.status == .off }
        #expect(off)
        #expect(host.audioState?.status == .off)
        await host.pipeline.settle()
        let sentAtOff = stream.sent.count
        try? await Task.sleep(for: .milliseconds(200))
        #expect(stream.sent.count == sentAtOff, "nothing more after AUDIO_SET off")

        viewer.detach()
        #expect(playback.events.last == .ended)
        host.sessionEnded()
        #expect(host.audioSender == nil)
    }

    // MARK: 4b

    /// Options › Bandwidth changed in session: the Host sets the live engine's `rateLimit` to its new setting,
    /// dropping Compressed's tile cap; `baseRateLimitChanged` puts back the stricter of the two, and keeps the new
    /// base for the next mode.
    @Test func baseRateLimitChanged_keepsCompressedTileCap() async {
        let queue = DispatchQueue(label: "test.engine.bandwidth")
        let pair = queue.sync { DarkoPair(queue: queue, width: 320, height: 240, video: true) }
        let stream = TestDarkoStream()
        let host = hostSession(for: pair, stream: stream)
        let viewer = DarkoViewerSession(fidelityMode: .hybridAuto, audioEnabled: false, playback: RecordingPlayback())
        viewer.attach(engine: pair.viewer, queue: queue)
        queue.sync { pair.start() }
        #expect(queue.sync { pair.host.rateLimit } == .auto)

        // Compressed with a 1 Mbit/s (125 000 B/s) tile cap.
        viewer.compressedParams = CompressedParams(maxVideoKbps: 2500, maxTileKbps: 1000, captureScalePct: 100,
                                                   holdVideo: false)
        viewer.fidelityMode = .compressed
        let compressed = await waitUntil(pair, stepMS: 1) { host.fidelity.mode == .compressed }
        #expect(compressed)
        #expect(queue.sync { pair.host.rateLimit } == .capped(bytesPerSecond: 125_000))

        /// What `HostController.bandwidthLimitMbit`'s setter does (its engine update, queued first), then the bridge.
        func hostSetsBandwidth(_ limit: RateLimit, bytesPerSecond: Int) -> RateLimit {
            queue.async { pair.host.rateLimit = limit }
            host.baseRateLimitChanged(bytesPerSecond)
            return queue.sync { pair.host.rateLimit }
        }
        #expect(hostSetsBandwidth(.megabits(25), bytesPerSecond: 3_125_000) == .capped(bytesPerSecond: 125_000),
                "25 Mbit/s: the tile cap is stricter")
        #expect(hostSetsBandwidth(.capped(bytesPerSecond: 50_000), bytesPerSecond: 50_000)
                == .capped(bytesPerSecond: 50_000), "a base under the tile cap wins")
        #expect(hostSetsBandwidth(.auto, bytesPerSecond: 0) == .capped(bytesPerSecond: 125_000),
                "Auto: the tile cap alone")

        // The new base outlives the mode: Hybrid has no tile cap, so the engine runs at the Host's setting.
        #expect(hostSetsBandwidth(.megabits(50), bytesPerSecond: 6_250_000) == .capped(bytesPerSecond: 125_000))
        viewer.fidelityMode = .hybridAuto
        let hybrid = await waitUntil(pair, stepMS: 1) { host.fidelity.mode == .hybridAuto }
        #expect(hybrid)
        #expect(queue.sync { pair.host.rateLimit } == .megabits(50))
        viewer.detach()
        host.sessionEnded()
    }

    // MARK: 5

    @Test func audioSourcePolicy_rules() {
        let viewers: Set<String> = ["app.darko.viewer"]
        let excludedAlways = viewers.union(AudioSourcePolicy.knownViewerBundleIDs)
        #expect(excludedAlways.isSuperset(of: ["com.kmedved.darko-display.viewer", "app.glassact.viewer"]))
        func decide(_ inputs: AudioSourceInputs, testTone: Bool = false,
                    loopback: AudioSourcePolicy.LoopbackRule = .excludeViewer) -> AudioSourceDecision {
            AudioSourcePolicy.decide(inputs, testTone: testTone, loopback: loopback, viewerBundleIDs: viewers)
        }

        // Off.
        let off = decide(AudioSourceInputs(enabled: false, windowID: 7, appPID: 42, sharedDisplayID: 1))
        #expect(off.key == nil && off.status == .off && !off.hasSound && off.problem.isEmpty)

        // The whole Mac, on the shared physical display.
        let desktop = decide(AudioSourceInputs(enabled: true, sharedDisplayID: 1))
        #expect(desktop.key == .desktop(display: 1) && desktop.status == .starting && desktop.hasSound)
        #expect(desktop.excludedBundleIDs == excludedAlways && desktop.avoidingDisplayIDs.isEmpty,
                "the Viewer apps are left out of every whole-Mac capture, not only on loopback")
        #expect(desktop.preferredDisplayID == 1)

        // One window shared: its app's sound (all its windows).
        let app = decide(AudioSourceInputs(enabled: true, windowID: 7, appPID: 42, appName: "Safari",
                                           sharedDisplayID: 1))
        #expect(app.key == .app(pid: 42, display: 1, name: "Safari"))
        let unnamed = decide(AudioSourceInputs(enabled: true, windowID: 7, appPID: 42, appName: "",
                                               sharedDisplayID: 1))
        #expect(unnamed.key == .app(pid: 42, display: 1, name: "App"))
        // …unless the Viewer asked for the whole Mac.
        let whole = decide(AudioSourceInputs(enabled: true, requestSource: .wholeMac, windowID: 7, appPID: 42,
                                             sharedDisplayID: 1))
        #expect(whole.key == .desktop(display: 1))
        // The window's app unknown (Astra #1b): no sound at all, never the whole Mac's (every other app's).
        for pid: pid_t? in [nil, 0, -1] {
            let unknownApp = decide(AudioSourceInputs(enabled: true, windowID: 7, appPID: pid, sharedDisplayID: 1))
            #expect(unknownApp.key == nil && !unknownApp.hasSound && unknownApp.status == .off, "pid \(String(describing: pid))")
            #expect(unknownApp.reason == AudioSourcePolicy.windowAppUnknownReason && !unknownApp.problem.isEmpty)
        }
        let unknownAppWholeMac = decide(AudioSourceInputs(enabled: true, requestSource: .wholeMac, windowID: 7,
                                                          sharedDisplayID: 1))
        #expect(unknownAppWholeMac.key == .desktop(display: 1), "the whole Mac asked for: the whole Mac")
        let fullDisplay = decide(AudioSourceInputs(enabled: true, windowID: 0, appPID: 42, sharedDisplayID: 1))
        #expect(fullDisplay.key == .desktop(display: 1))

        // The virtual display: never a filter on it.
        let onVirtual = decide(AudioSourceInputs(enabled: true, sharedDisplayID: 9, virtualDisplayID: 9))
        #expect(onVirtual.key == .desktop(display: 0))
        #expect(onVirtual.avoidingDisplayIDs == [9] && onVirtual.preferredDisplayID == nil)
        let appOnVirtual = decide(AudioSourceInputs(enabled: true, windowID: 7, appPID: 42, appName: "Notes",
                                                    sharedDisplayID: 9, virtualDisplayID: 9))
        #expect(appOnVirtual.key == .app(pid: 42, display: 0, name: "Notes"))
        #expect(appOnVirtual.avoidingDisplayIDs == [9])
        let besideVirtual = decide(AudioSourceInputs(enabled: true, sharedDisplayID: 1, virtualDisplayID: 9))
        #expect(besideVirtual.key == .desktop(display: 1) && besideVirtual.avoidingDisplayIDs == [9])

        // The lock, and agents.
        let locked = decide(AudioSourceInputs(enabled: true, sharedDisplayID: 1, isScreenLocked: true))
        #expect(locked.key == nil && locked.status == .locked && !locked.problem.isEmpty)
        let agent = decide(AudioSourceInputs(enabled: true, sharedDisplayID: 1, isAgentPeer: true), testTone: true)
        #expect(agent.key == nil && agent.status == .off && !agent.problem.isEmpty)
        let lockedAgent = decide(AudioSourceInputs(enabled: true, isScreenLocked: true, isAgentPeer: true))
        #expect(lockedAgent.status == .off, "an agent never gets sound, locked or not")

        // A Viewer on this Mac: the whole Mac without the Viewer apps, or nothing.
        let loop = decide(AudioSourceInputs(enabled: true, sharedDisplayID: 1, isLoopbackPeer: true))
        #expect(loop.key == .desktop(display: 1) && loop.excludedBundleIDs == excludedAlways)
        // …and one that dialed this Mac's LAN, Bonjour or Tailscale address: still without them, even when the
        // caller names no Viewer apps.
        let lan = AudioSourcePolicy.decide(AudioSourceInputs(enabled: true, sharedDisplayID: 1), viewerBundleIDs: [])
        #expect(lan.key == .desktop(display: 1) && lan.excludedBundleIDs == AudioSourcePolicy.knownViewerBundleIDs)
        #expect(decide(AudioSourceInputs(enabled: true), testTone: true).excludedBundleIDs == excludedAlways)
        let loopOff = decide(AudioSourceInputs(enabled: true, sharedDisplayID: 1, isLoopbackPeer: true),
                             loopback: .disable)
        #expect(loopOff.key == nil && loopOff.status == .off && !loopOff.problem.isEmpty)

        // A synthetic Host: the tone (still not for agents, nor while locked).
        #expect(decide(AudioSourceInputs(enabled: true), testTone: true).key == .test)
        #expect(decide(AudioSourceInputs(enabled: true, isScreenLocked: true), testTone: true).status == .locked)

        // The Viewers left out.
        #expect(AudioSourcePolicy.defaultViewerBundleIDs(hostBundleID: "app.darko.host")
                == AudioSourcePolicy.knownViewerBundleIDs.union(["app.darko.viewer"]))
        #expect(AudioSourcePolicy.defaultViewerBundleIDs(hostBundleID: "com.kmedved.darko-display.host")
                == AudioSourcePolicy.knownViewerBundleIDs)
        #expect(AudioSourcePolicy.defaultViewerBundleIDs(hostBundleID: nil) == AudioSourcePolicy.knownViewerBundleIDs)

        // Loopback addresses.
        for address in ["127.0.0.1", "127.0.0.1:4433", "::1", "[::1]:4433", "localhost", "::ffff:127.0.0.1",
                        "fe80::1%lo0".replacingOccurrences(of: "fe80::1", with: "::1")] {
            #expect(AudioSourcePolicy.isLoopback(address: address), "\(address)")
        }
        for address in ["192.168.1.20", "10.0.0.127", "[fe80::1]:4433", "example.com", ""] {
            #expect(!AudioSourcePolicy.isLoopback(address: address), "\(address)")
        }
    }
    // MARK: 6

    /// Astra #1b: one window shared, its app not known yet. The Host captures nothing (never the whole Mac, every
    /// other app's sound), says so, looks the window's owner up again, and captures that app once it is known.
    @Test func singleWindow_unknownApp_noSoundUntilItsAppIsKnown() async {
        let queue = DispatchQueue(label: "test.engine.window-audio")
        let pair = queue.sync { DarkoPair(queue: queue, width: 320, height: 240, video: false) }
        let stream = TestDarkoStream()
        let owners = WindowOwners()
        let made = MadeSources()
        let options = DarkoHostSession.Options(stateDebounceSeconds: 0.08, statePollSeconds: 0.02,
                                               captureTargetDebounceSeconds: 0, testTone: false,
                                               watchesScreenLock: false, windowOwnerRetrySeconds: 0.05)
        let host = DarkoHostSession(encodeQueue: queue, options: options, makeAudioSource: { key, decision, queue in
            made.keys.append(key)
            made.decisions.append(decision)
            guard case .app = key else { return .failed("unexpected source \(key)") }
            return .source(SyntheticAudio(queue: queue, environment: [:], isolatedStarts: true),
                           line: "Audio: the window's app (test).")
        }, windowOwner: { owners.lookup($0) })
        host.sessionBegan(darkoStream: stream, peer: DarkoPeer())
        queue.sync { host.configure(engine: pair.host, darkoStream: stream) { _ in } }
        host.captureTargetChanged(windowID: 7, sharedDisplayID: 1, virtualDisplayID: nil)
        let viewer = DarkoViewerSession(fidelityMode: .hybridAuto, audioEnabled: true, playback: RecordingPlayback())
        viewer.attach(engine: pair.viewer, queue: queue)
        queue.sync { pair.start() }

        let waiting = await waitUntil(pair) { viewer.audioState?.status == .off }
        #expect(waiting, "AUDIO_STATE: off while the window's app is unknown")
        #expect(viewer.audioState?.problem.isEmpty == false)
        #expect(host.audioState?.status == .off)
        let lookupsBefore = owners.lookups
        try? await Task.sleep(for: .milliseconds(300))
        await drainMain()
        #expect(made.keys.isEmpty, "nothing captured: never the whole Mac (\(made.keys))")
        #expect(owners.lookups > lookupsBefore, "the window's owner is looked up again")

        owners.set(7, owner: (pid: 42, name: "Safari"))
        let capturing = await waitUntil(pair, timeout: 20) { viewer.audioState?.status == .capturing }
        #expect(capturing, "the app's sound once its app is known")
        #expect(made.keys == [.app(pid: 42, display: 1, name: "Safari")])
        #expect(!made.keys.contains { if case .desktop = $0 { true } else { false } })
        let lookupsAtCapture = owners.lookups
        try? await Task.sleep(for: .milliseconds(200))
        await drainMain()
        #expect(owners.lookups == lookupsAtCapture, "no more lookups once the app is known")
        viewer.detach()
        host.sessionEnded()
    }

    // MARK: 7

    /// Astra #2: the first dial in Strict Lossless to a Host not seen before offers video (it may be a darko Host);
    /// a stock Glass Act Host then streams video and may never send a lossless keyframe. The session asks the app
    /// once to dial again without video, keeps the picture (and input) closed meanwhile, and the tile-only dial
    /// shows from its first lossless keyframe. Without a handler, or past the grace, the picture is never left
    /// black.
    @Test func stockHost_strictFirstDial_asksForTileOnlyReconnect() async {
        let queue = DispatchQueue(label: "test.engine.stock-strict")
        let viewer = DarkoViewerSession(fidelityMode: .strictLossless, audioEnabled: false,
                                        playback: RecordingPlayback())
        var asked = 0
        viewer.onStockHostNeedsTileOnlyReconnect = { asked += 1 }
        let firstDecoders = viewer.videoDecoders(base: DarkoPair.mockDecoders)
        #expect(firstDecoders.caps == DarkoPair.mockDecoders.caps, "a Host not seen yet: dialed with video")
        let first = queue.sync {
            DarkoPair(queue: queue, width: 320, height: 240, video: true, viewerDecoders: firstDecoders)
        }
        viewer.attach(engine: first.viewer, queue: queue)
        queue.sync { first.start() }
        await drainMain()
        #expect(viewer.hostCapsKnown && !viewer.hostSupportsDarko)
        #expect(asked == 1, "the app is asked to dial again without video")
        #expect(viewer.awaitingTileOnlyReconnect)
        #expect(viewer.shouldHidePictureUntilExactKeyframe && viewer.shouldBlockInput, "closed while it dials")
        #expect(viewer.lastHostSupportsDarko == false)

        // The app's reconnect: no video offered, whatever it knows of the Host.
        viewer.detach()
        let decoders = viewer.videoDecoders(base: DarkoPair.mockDecoders, knownStockHost: false)
        #expect(decoders.caps == 0, "the tile-only dial")
        let second = queue.sync {
            DarkoPair(queue: queue, width: 320, height: 240, video: true, viewerDecoders: decoders)
        }
        viewer.attach(engine: second.viewer, queue: queue)
        queue.sync { second.start() }
        await drainMain()
        #expect(asked == 1, "asked once: the tile-only dial needs nothing more")
        #expect(!viewer.awaitingTileOnlyReconnect)
        #expect(!viewer.needsReconnectForStockFallback)
        #expect(viewer.shouldHidePictureUntilExactKeyframe && viewer.shouldBlockInput,
                "hidden until the first lossless keyframe")
        queue.sync {
            second.frame.fillGradient()
            second.encodeFrame()
        }
        let revealed = await waitUntil(second) { !viewer.shouldHidePictureUntilExactKeyframe }
        #expect(revealed, "the first lossless keyframe reveals the picture")
        #expect(!viewer.shouldBlockInput, "input opens with the picture")
        let (video, kf) = queue.sync { (second.host.stats.videoColdStarts, second.viewer.stats.keyframesApplied) }
        #expect(video == 0 && kf >= 1)
        viewer.detach()

        // No handler: the dial with video shows its picture (best effort) and says a reconnect would apply Strict.
        let plain = DarkoViewerSession(fidelityMode: .strictLossless, audioEnabled: false,
                                       playback: RecordingPlayback())
        let plainDecoders = plain.videoDecoders(base: DarkoPair.mockDecoders)
        let third = queue.sync {
            DarkoPair(queue: queue, width: 320, height: 240, video: true, viewerDecoders: plainDecoders)
        }
        plain.attach(engine: third.viewer, queue: queue)
        queue.sync { third.start() }
        await drainMain()
        #expect(plain.isBestEffortStrictLossless && !plain.awaitingTileOnlyReconnect)
        #expect(!plain.shouldHidePictureUntilExactKeyframe && !plain.shouldBlockInput, "never black for good")
        #expect(plain.needsReconnectForStockFallback)
        plain.detach()

        // A handler that never dials again: the picture shows once the grace has passed.
        let stuck = DarkoViewerSession(fidelityMode: .strictLossless, audioEnabled: false,
                                       playback: RecordingPlayback())
        stuck.tileOnlyReconnectGraceSeconds = 0.2
        var stuckAsked = 0
        stuck.onStockHostNeedsTileOnlyReconnect = { stuckAsked += 1 }
        let stuckDecoders = stuck.videoDecoders(base: DarkoPair.mockDecoders)
        let fourth = queue.sync {
            DarkoPair(queue: queue, width: 320, height: 240, video: true, viewerDecoders: stuckDecoders)
        }
        stuck.attach(engine: fourth.viewer, queue: queue)
        queue.sync { fourth.start() }
        await drainMain()
        #expect(stuckAsked == 1 && stuck.shouldHidePictureUntilExactKeyframe)
        let shown = await waitFor(timeout: 5) { !stuck.shouldHidePictureUntilExactKeyframe }
        #expect(shown, "past the grace the picture shows, best effort")
        #expect(!stuck.awaitingTileOnlyReconnect && !stuck.shouldBlockInput)
        stuck.detach()
    }

    // MARK: 8

    /// Astra #6: a live switch from Hybrid to Compressed with automatic parameters caps video and tiles (and scales
    /// the capture), and sends QUALITY with smooth motion at once; back to Hybrid restores the balanced QUALITY. A
    /// Viewer that sends zeros in Compressed gets the same caps from the Host.
    @Test func liveSwitch_hybridToCompressed_capsAndSmoothMotion() async {
        #expect(DarkoHostSession.compressedDefaults == DarkoViewerSession.compressedDefaults,
                "the Host and the Viewer fill in the same caps")
        let defaults = DarkoViewerSession.compressedDefaults
        #expect(defaults.maxVideoKbps > 0 && defaults.maxTileKbps > 0 && defaults.captureScalePct > 0)
        #expect(DarkoViewerSession.effectiveCompressedParams(.automatic) == defaults)
        #expect(DarkoHostSession.compressedParamsWithFloor(.automatic) == defaults)
        let explicit = CompressedParams(maxVideoKbps: 2500, maxTileKbps: 0, captureScalePct: 100, holdVideo: true)
        #expect(DarkoViewerSession.effectiveCompressedParams(explicit)
                == CompressedParams(maxVideoKbps: 2500, maxTileKbps: defaults.maxTileKbps, captureScalePct: 100,
                                    holdVideo: true), "a cap chosen stays; 100 % stays native")
        #expect(DarkoHostSession.compressedParamsWithFloor(explicit) == DarkoViewerSession.effectiveCompressedParams(explicit))
        #expect(DarkoViewerSession.fidelitySet(mode: .hybridAuto, params: explicit).params == .automatic)

        let queue = DispatchQueue(label: "test.engine.compressed-quality")
        let box = HostSessionBox()
        let pair = queue.sync {
            DarkoPair(queue: queue, width: 320, height: 240, video: true) { box.session?.wrapEncoder($0) ?? $0 }
        }
        let scales = ScaleRequests()
        let stream = TestDarkoStream()
        let host = hostSession(for: pair, stream: stream, scales: scales)
        box.session = host
        let viewer = DarkoViewerSession(fidelityMode: .hybridAuto, audioEnabled: false, playback: RecordingPlayback())
        #expect(viewer.compressedParams == .automatic)
        viewer.attach(engine: pair.viewer, queue: queue)
        queue.sync { pair.start() }
        await drainMain()
        #expect(viewer.hostSupportsDarko)
        #expect(viewer.qualityInForce == .balanced)
        func qualities() -> [(floor: UInt8, pref: UInt8)] {
            queue.sync {
                pair.hostReceived.compactMap {
                    if case .quality(_, let floor, let pref) = $0 { (floor: floor, pref: pref) } else { nil }
                }
            }
        }
        #expect(qualities().isEmpty, "Hybrid's handshake leaves the app's QUALITY")

        // → Compressed, live.
        viewer.fidelityMode = .compressed
        let applied = await waitUntil(pair, stepMS: 1) { host.fidelity.mode == .compressed }
        #expect(applied)
        #expect(host.fidelity.params == defaults, "non-zero ceilings, not unlimited")
        #expect(host.encoderCeilingBitsPerSecond == Int(defaults.maxVideoKbps) * 1000)
        #expect(queue.sync { pair.host.rateLimit } == .capped(bytesPerSecond: Int(defaults.maxTileKbps) * 125))
        let smooth = await waitUntil(pair) { qualities().last?.pref == 2 }
        #expect(smooth, "QUALITY with smooth motion, live")
        #expect(qualities().count == 1 && qualities().last?.floor == 0)
        #expect(viewer.qualityInForce == DarkoViewerSession.QualityPrefs(floor: 0, motionPreference: 2))
        #expect(viewer.qualityPoliciesSent == 1)
        let policy = queue.sync { pair.viewer.initialQualityPolicy }
        #expect(policy?.floor == 0 && policy?.preferSharpness == false && policy?.preferSmoothness == true,
                "a re-HELLO repeats it")
        await drainMain()
        #expect(scales.requests.last == Int(defaults.captureScalePct), "the Host is asked for the default scale")

        // A parameter change inside Compressed: FIDELITY_SET again, QUALITY unchanged.
        viewer.compressedParams = CompressedParams(maxVideoKbps: 2000)
        let capped = await waitUntil(pair, stepMS: 1) { host.fidelity.params.maxVideoKbps == 2000 }
        #expect(capped)
        #expect(host.fidelity.params.maxTileKbps == defaults.maxTileKbps)
        #expect(viewer.qualityPoliciesSent == 1)

        // → Hybrid: the balanced QUALITY again, no caps.
        viewer.fidelityMode = .hybridAuto
        let hybrid = await waitUntil(pair, stepMS: 1) { host.fidelity.mode == .hybridAuto }
        #expect(hybrid)
        let balanced = await waitUntil(pair) { qualities().count == 2 }
        #expect(balanced)
        #expect(qualities().last.map { $0.floor == 0 && $0.pref == 0 } == true)
        #expect(viewer.qualityInForce == .balanced && viewer.qualityPoliciesSent == 2)
        #expect(host.encoderCeilingBitsPerSecond == nil)

        // A Viewer that sends Compressed with zeros (an older one): the Host fills in the same caps.
        let zeros = DarkoExtMessage.fidelitySet(DarkoFidelitySet(mode: .compressed, params: .automatic))
        queue.sync { pair.viewer.sendDarkoExtension(sub: zeros.sub, body: zeros.encodePayload()) }
        let floored = await waitUntil(pair, stepMS: 1) { host.fidelity.mode == .compressed }
        #expect(floored)
        #expect(host.fidelity.params == defaults)
        #expect(host.encoderCeilingBitsPerSecond == Int(defaults.maxVideoKbps) * 1000)
        viewer.detach()
        host.sessionEnded()
    }
}

// MARK: - Helpers

/// The Host session, for an encoder factory made before it.
private final class HostSessionBox: @unchecked Sendable {
    var session: DarkoHostSession?
}

/// Window owners for a Host session's `windowOwner` lookup, and how often it was asked.
private final class WindowOwners: @unchecked Sendable {
    private let lock = NSLock()
    private var owners: [UInt32: (pid: pid_t, name: String)] = [:]
    private var count = 0

    func set(_ windowID: UInt32, owner: (pid: pid_t, name: String)?) {
        lock.lock()
        owners[windowID] = owner
        lock.unlock()
    }

    func lookup(_ windowID: UInt32) -> (pid: pid_t, name: String)? {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return owners[windowID]
    }

    var lookups: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

/// The sources a test's maker was asked for (main actor).
@MainActor
private final class MadeSources {
    var keys: [AudioKey] = []
    var decisions: [AudioSourceDecision] = []
}

private extension DarkoHostSession {
    /// `liveCeilingEncoders`, read on the engine queue.
    func liveCeilingEncoders(on queue: DispatchQueue) -> [BitrateCeilingEncoder] {
        queue.sync { liveCeilingEncoders }
    }
}

private extension AudioStreamMessage {
    var format: AudioFormatMessage? { if case .format(let f) = self { f } else { nil } }
    var packets: AudioPacketsMessage? { if case .packets(let p) = self { p } else { nil } }
    var isPackets: Bool { packets != nil }
}

/// Real time only (no engines to run).
@MainActor
private func waitFor(timeout: Double = 10, _ condition: @MainActor () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        await drainMain()
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}
