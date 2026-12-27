import Foundation
import os
import Testing
import GlassActWire
import GlassActCore
import GlassActTransport
import DarkoCore
import DarkoAudioWire
import DarkoAudioHost
@testable import DarkoHostEngine
@testable import DarkoViewerEngine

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

    // MARK: Fidelity

    /// Strict Lossless asked for at the handshake: EXT_HELLO, FIDELITY_SET and AUDIO_SET reach the Host ahead of
    /// HELLO_OK, so even with video negotiated the first picture is the lossless keyframe (no q90 paint, no video
    /// cold start); the Host then reports the picture exact.
    @Test func negotiation_strictLosslessBeforeHelloOK() async {
        let queue = DispatchQueue(label: "test.engine.negotiation")
        let pair = queue.sync { DarkoPair(queue: queue, width: 320, height: 320, video: true) }
        let stream = TestDarkoStream()
        let host = hostSession(for: pair, stream: stream)
        let viewer = DarkoViewerSession(fidelityMode: .strictLossless, audioEnabled: false,
                                        playback: RecordingPlayback())
        viewer.attach(engine: pair.viewer, queue: queue)
        queue.sync { pair.start() }

        let (helloOK, extHello, fidelitySet, audioSet) = queue.sync {
            (pair.helloOKIndex, pair.indexOfDarkoSub(DarkoExtHello.sub),
             pair.indexOfDarkoSub(DarkoFidelitySet.sub), pair.indexOfDarkoSub(DarkoAudioSet.sub))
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
        #expect(host.viewerHello?.features == DarkoViewerSession.defaultFeatures)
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

        #expect(await waitUntil(pair) { viewer.fidelityState?.exact == true },
                "FIDELITY_STATE reports the settled picture exact")
        #expect(viewer.hostSupportsDarko)
        #expect(viewer.hostExtHello?.features == DarkoFeatures.all.union(.pausesInputLease))
        #expect(viewer.activeFeatures == DarkoViewerSession.defaultFeatures && host.activeFeatures == viewer.activeFeatures)
        #expect(viewer.hostExtHello?.codecs == [DarkoWire.Codec.aacELD])
        #expect(viewer.fidelityState?.mode == .strictLossless)
        #expect(viewer.fidelityState?.status == .applied)
        #expect(viewer.fidelityState?.videoActive == false)
        #expect(viewer.fidelityState?.captureWidth == 320)
        #expect(!viewer.isBestEffortStrictLossless)
        #expect(!viewer.shouldHidePictureUntilExactKeyframe)
        #expect(host.lastSentFidelityState?.exact == true)
        viewer.detach()
        host.sessionEnded()
    }

    /// Live switches from the Viewer: Hybrid with a live region → Strict Lossless dissolves it at once and vetoes
    /// auto-scale; → Compressed applies its caps (tile rate limit, encoder ceiling on every encoder, quiet floor,
    /// no overlay handoff) and asks the Host for its capture scale.
    @Test func liveSwitch_hybridToStrictAndCompressed() async {
        #expect(DarkoHostSession.rateLimit(base: .auto, tileCapKbps: 1000) == .capped(bytesPerSecond: 125_000))
        #expect(DarkoHostSession.rateLimit(base: .capped(bytesPerSecond: 50_000), tileCapKbps: 1000)
                == .capped(bytesPerSecond: 50_000))
        #expect(DarkoHostSession.rateLimit(base: .auto, tileCapKbps: nil) == .auto)

        let queue = DispatchQueue(label: "test.engine.live-switch")
        let pair = queue.sync { DarkoPair(queue: queue, width: Self.side, height: Self.side, video: true) }
        let scales = ScaleRequests()
        let stream = TestDarkoStream()
        let host = hostSession(for: pair, stream: stream, scales: scales)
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
        // The app's ceiling reaches the live region at once, under the link's own cap, and lifts as it came.
        let caps = queue.sync { () -> [Int?] in
            let encoder = pair.encoders.made.last
            let before = encoder?.bitrateCaps ?? []
            pair.host.videoBitrateCeiling = 1_000_000
            pair.host.videoBitrateCeiling = 1_000_000
            pair.host.videoBitrateCeiling = .max
            pair.host.videoBitrateCeiling = nil
            return [before.last ?? 0] + (encoder?.bitrateCaps.dropFirst(before.count) ?? [])
        }
        let link = caps[0]
        #expect((link ?? .max) > 1_000_000, "Hybrid: the link's cap alone")
        #expect(caps == [link, 1_000_000, link ?? .max, link])

        // → Strict Lossless.
        viewer.fidelityMode = .strictLossless
        #expect(await waitUntil(pair, stepMS: 1) { host.fidelity.mode == .strictLossless })
        let afterStrict = queue.sync {
            (pair.host.activeVideoRegionCount, pair.host.stats.videoRegionsDissolved, pair.host.videoSuppressed,
             pair.host.lossyFirstPaintEnabled)
        }
        #expect(afterStrict.0 == 0, "the live region dissolves")
        #expect(afterStrict.1 == dissolvedBefore + 1)
        #expect(afterStrict.2 && !afterStrict.3)
        #expect(!host.allowsAutoScale(), "Strict vetoes the auto-scale rung")
        #expect(await waitUntil(pair) { viewer.fidelityState?.mode == .strictLossless })
        let formedInStrict = queue.sync {
            let formed = pair.host.stats.videoRegionsFormed
            pair.churn(&rng, ticks: 20)
            return pair.host.stats.videoRegionsFormed - formed
        }
        #expect(formedInStrict == 0, "no region forms in Strict")
        #expect(queue.sync { pair.settle(maxSimMS: 120_000) })
        #expect(queue.sync { pair.canvasMatchesFrame() })
        #expect(scales.requests == [nil], "Strict asks once a session for native (a no-op on a native capture)")

        // → Compressed: 3.5 Mbit/s video, 1.5 Mbit/s tiles, 75 % capture, held video.
        viewer.fidelityMode = .compressed
        #expect(await waitUntil(pair, stepMS: 1) { host.fidelity.mode == .compressed })
        #expect(host.fidelity.params == .default)
        let knobs = queue.sync {
            (pair.host.videoSuppressed, pair.host.lossyFirstPaintEnabled, pair.host.overlayHandoff,
             pair.host.regionQuietFloorTicks, pair.host.rateLimit)
        }
        #expect(!knobs.0 && knobs.1)
        #expect(knobs.2 == false, "Compressed keeps the lossy picture (no overlay handoff)")
        #expect(knobs.3 == DarkoHostSession.Options.forTests.holdVideoQuietFloorTicks)
        #expect(knobs.4 == .capped(bytesPerSecond: 187_500))
        #expect(queue.sync { pair.host.videoBitrateCeiling } == 3_500_000)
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
        let newest = queue.sync { pair.encoders.made.count > encodersBefore ? pair.encoders.made.last : nil }
        #expect(newest != nil)
        if let caps = newest.map({ encoder in queue.sync { encoder.bitrateCaps } }) {
            #expect(!caps.isEmpty)
            #expect(caps.allSatisfy { ($0 ?? .max) <= 3_500_000 }, "no cap above the ceiling reaches the encoder")
        }
        #expect(await waitUntil(pair) {
            viewer.fidelityState?.mode == .compressed && viewer.fidelityState?.videoActive == true
        })
        #expect(viewer.fidelityState?.exact == false, "a scaled capture with live video is not exact")

        // Back to Strict: the capture comes back to native.
        viewer.fidelityMode = .strictLossless
        #expect(await waitUntil(pair) { scales.requests.count == 3 })
        #expect(scales.requests == [nil, 75, nil])
        #expect(!host.isCaptureScaled)
        #expect(queue.sync { pair.darkoSubsToHost.count { $0 == DarkoFidelitySet.sub } } == 4)
        viewer.detach()
        host.sessionEnded()
    }

    /// With a Viewer that shows reduced HEVC (`WireCaps.videoReducedHEVC`) and HEVC the codec, a live switch
    /// to Compressed scales the motion, not the capture: the engine's motion-scale ceiling takes the 75 %, the capture
    /// stays native (no engine rebuild, no new geometry), and leaving Compressed lifts the ceiling. Without the bit, or
    /// on a codec that doesn't take the ceiling (the mock's, as Glass Act's AV1), the capture is scaled as before.
    @Test(arguments: [(true, true), (false, true), (true, false)])
    func compressedScalesTheMotionNotTheCaptureWithTheViewersBit(_ c: (bit: Bool, hevc: Bool)) async {
        let queue = DispatchQueue(label: "test.engine.motion-scale")
        let pair = queue.sync {
            DarkoPair(queue: queue, width: Self.side, height: Self.side, video: true,
                      viewerDecoders: c.hevc ? DarkoPair.hevcDecoders(reducedHEVC: c.bit)
                          : ViewerVideoDecoders(caps: WireCaps.bit(forVideoCodec: MockVideoEncoder.mockCodecID)
                                                | (c.bit ? WireCaps.videoReducedHEVC : 0)) { _ in MockVideoDecoder() },
                      hostCodecs: [c.hevc ? VideoCodec.hevc : MockVideoEncoder.mockCodecID])
        }
        let scales = ScaleRequests()
        let host = hostSession(for: pair, stream: TestDarkoStream(), scales: scales)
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

        viewer.fidelityMode = .compressed
        #expect(await waitUntil(pair, stepMS: 1) { host.fidelity.mode == .compressed })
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
        #expect(await waitUntil(pair, stepMS: 1) { host.fidelity.mode == .hybridAuto })
        #expect(queue.sync { pair.host.motionScaleCeilingPercent } == nil, "Hybrid again: no ceiling")
        viewer.detach()
        host.sessionEnded()
    }

    /// Never both scales. A Viewer with the reduced-HEVC bit that also takes AV1 first (Glass Act's AV1
    /// preferred): the region's codec doesn't take the motion scale, so Compressed scales the capture and leaves the
    /// ceiling off (both would code the video at 75 % of a 75 % capture).
    @Test func compressedNeverScalesBothOnAMixedAV1Peer() async {
        let queue = DispatchQueue(label: "test.engine.mixed-av1")
        let decoders = ViewerVideoDecoders(caps: WireCaps.videoHEVC | WireCaps.videoAV1GlassAct | WireCaps.videoReducedHEVC) { _ in
            DarkoPair.FlatDecoder()
        }
        let pair = queue.sync {
            DarkoPair(queue: queue, width: Self.side, height: Self.side, video: true, viewerDecoders: decoders,
                      hostCodecs: [VideoCodec.av1, VideoCodec.hevc], av1FromGlassAct: true)
        }
        let scales = ScaleRequests()
        let host = hostSession(for: pair, stream: TestDarkoStream(), scales: scales)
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
        viewer.fidelityMode = .compressed
        #expect(await waitUntil(pair, stepMS: 1) { host.fidelity.mode == .compressed })
        await drainMain()
        #expect(scales.requests.contains(75), "the capture is scaled: \(scales.requests)")
        #expect(queue.sync { pair.host.motionScaleCeilingPercent } == nil, "and the motion isn't, on top")
        viewer.detach()
        host.sessionEnded()
    }

    /// A dial into Compressed — its `FIDELITY_SET` comes before HELLO_OK, so the Viewer's caps aren't known
    /// yet. The video and tile caps apply at once; whether the capture or only the motion is scaled waits for HELLO_OK:
    /// a capable Viewer's capture stays native (no rebuild at connect), a legacy one's is scaled as before.
    @Test(arguments: [true, false])
    func aDialIntoCompressedDecidesTheCaptureScaleAfterHello(_ capable: Bool) async {
        let queue = DispatchQueue(label: "test.engine.dial-compressed")
        let pair = queue.sync {
            DarkoPair(queue: queue, width: Self.side, height: Self.side, video: true,
                      viewerDecoders: DarkoPair.hevcDecoders(reducedHEVC: capable), hostCodecs: [VideoCodec.hevc])
        }
        let scales = ScaleRequests()
        let host = hostSession(for: pair, stream: TestDarkoStream(), scales: scales)
        let viewer = DarkoViewerSession(fidelityMode: .compressed, audioEnabled: false, playback: RecordingPlayback())
        viewer.attach(engine: pair.viewer, queue: queue)
        var rng = SplitMix64(seed: 0x10B)
        queue.sync {
            pair.start()
            pair.frame.fillRandom(&rng)
            pair.encodeFrame()
        }
        #expect(await waitUntil(pair, stepMS: 1) { host.fidelity.mode == .compressed })
        #expect(queue.sync { pair.host.videoBitrateCeiling } == 3_500_000, "the video cap at once")
        #expect(await waitUntil(pair) { queue.sync { pair.host.state == .running } })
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

        #expect(await waitUntil(pair) { scales.requests.count == 1 })
        #expect(scales.requests == [nil], "native, once, though this session saw no rung")
        #expect(await waitUntil(pair) { viewer.fidelityState?.status == .partial }, "Strict waits for its native capture")
        let wronglyExact = await waitUntil(pair, timeout: 1) { viewer.fidelityState?.exact == true }
        #expect(!wronglyExact, "never exact while the Host says the capture is reduced")
        #expect(host.lastSentFidelityState?.exact == false)
        #expect(host.lastSentFidelityState?.rungHalved == false)

        // The Host's rebuild at native: its engine is configured, and the capture read again.
        capture.reduced = false
        queue.sync { host.configure(engine: pair.host, darkoStream: stream) { pct in scales.requests.append(pct) } }
        #expect(await waitUntil(pair) { viewer.fidelityState?.exact == true }, "exact once the capture is native")
        #expect(viewer.fidelityState?.status == .applied)
        #expect(!host.isCaptureScaled)

        // Once a session: Strict again on a native capture asks for nothing more.
        viewer.fidelityMode = .hybridAuto
        #expect(await waitUntil(pair, stepMS: 1) { host.fidelity.mode == .hybridAuto })
        viewer.fidelityMode = .strictLossless
        #expect(await waitUntil(pair, stepMS: 1) { host.fidelity.mode == .strictLossless })
        await drainMain()
        #expect(scales.requests == [nil])
        viewer.detach()
        host.sessionEnded()
    }

    /// The peer behind a session: an agent's certificate or none at all gets no sound (fails closed); a Viewer's
    /// certificate is a Viewer.
    @Test func darkoPeer_failsClosedWithoutCertificate() {
        let none = DarkoPeer(certificate: nil)
        #expect(none.isAgent, "no certificate: treated as an agent")
        #expect(DarkoPeer(certificate: QUICTransport.PeerCertificate(fingerprint: "aa", commonName: "glassact-agent")).isAgent)
        let viewer = DarkoPeer(certificate: QUICTransport.PeerCertificate(fingerprint: "bb",
                                                                          commonName: "Glass Act Viewer"))
        #expect(!viewer.isAgent && viewer.fingerprint == "bb")
        let decision = AudioSourcePolicy.decide(AudioSourceInputs(enabled: true, sharedDisplayID: 1,
                                                                  isAgentPeer: none.isAgent))
        #expect(decision.key == nil && !decision.hasSound, "no sound captured for a peer without a certificate")
    }

    // MARK: A stock Host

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
        #expect(viewer.hostCapsKnown)
        #expect(!viewer.hostSupportsDarko)
        #expect(viewer.lastHostSupportsDarko == false)
        #expect(!viewer.isBestEffortStrictLossless)
        #expect(!viewer.needsReconnectForStockFallback)
        #expect(queue.sync { first.viewer.initialQualityPolicy == nil }, "Hybrid keeps the stock policy")

        // Live to Strict: best effort, and its no-video dial needs a reconnect.
        viewer.fidelityMode = .strictLossless
        #expect(viewer.isBestEffortStrictLossless)
        #expect(viewer.needsReconnectForStockFallback)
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
        #expect(await waitUntil(second) { !viewer.shouldHidePictureUntilExactKeyframe }, "the first lossless keyframe reveals the picture")
        let (video, kf) = queue.sync { (second.host.stats.videoColdStarts, second.viewer.stats.keyframesApplied) }
        #expect(video == 0 && kf >= 1)
        #expect(queue.sync { second.darkoSubsToHost }.isEmpty)

        // Back to Hybrid on this no-video dial: another reconnect; Compressed takes video too.
        viewer.fidelityMode = .hybridAuto
        #expect(viewer.needsReconnectForStockFallback)
        viewer.fidelityMode = .compressed
        #expect(viewer.needsReconnectForStockFallback)
        #expect(!viewer.isBestEffortStrictLossless)
        viewer.detach()
        #expect(viewer.lastHostSupportsDarko == false)
    }

    // MARK: Sound

    /// The Mac's sound end to end: AUDIO_SET at the handshake → the Host's pipeline (a tone, AAC-ELD) →
    /// `AudioStreamSender` → the darko stream → the Viewer session's deframer → its output; AUDIO_STATE goes
    /// starting → capturing → off; after a stream reset the format goes again before any packets.
    @Test func audio_endToEndPipelineToDeframer() async throws {
        let queue = DispatchQueue(label: "test.engine.audio")
        let playback = RecordingPlayback()
        let viewer = DarkoViewerSession(fidelityMode: .hybridAuto, audioEnabled: true, playback: playback)
        let pair = queue.sync { DarkoPair(queue: queue, width: 320, height: 240, video: false) }
        let stream = TestDarkoStream { [weak viewer] data in
            viewer?.receiveDarkoStream(data, arrivalUS: MonotonicClock.nowUS)
        }
        let made = Log<AudioSourceDecision>()
        let host = hostSession(for: pair, stream: stream) { _, decision, queue in
            made.append(decision)
            return .source(ToneSource(queue: queue), line: "Audio: a tone (test).")
        }
        viewer.attach(engine: pair.viewer, queue: queue)
        queue.sync { pair.start() }

        let capturing = await waitUntil(pair, timeout: 20) {
            viewer.audioState?.status == .capturing && stream.messages.count { $0.packets != nil } >= 10
        }
        #expect(capturing, "the tone reaches the stream and AUDIO_STATE says capturing")
        #expect(made.all.map(\.key) == [.desktop()] && made.all.map(\.status) == [.starting])
        let states = queue.sync { pair.viewerReceived }.compactMap { message -> AudioCaptureStatus? in
            guard case .darkoExtension(let sub, let body) = message,
                  case .audioState(let state)? = DarkoExtMessage.decode(sub: sub, payload: body[...]) else { return nil }
            return state.status
        }
        #expect(states.first == .starting && states.last == .capturing)
        #expect(viewer.audioState?.source == .desktop)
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
        let now = MonotonicClock.nowUS
        #expect(packets.allSatisfy { $0.captureUS > 0 && $0.captureUS <= now && now - $0.captureUS < 60_000_000 },
                "capture times on the Host clock")
        #expect(packets.allSatisfy { !$0.packets.isEmpty })

        // The Viewer's end: the same messages, deframed.
        #expect(await waitFor { playback.packets.count >= packets.count })
        #expect(Array(playback.messages.prefix(messages.count)) == messages)
        #expect(playback.events.first == .started(away: false))

        // A stream reset: the format goes again ahead of the next packets.
        stream.reset()
        viewer.darkoStreamDidReset()
        #expect(await waitFor {
            let all = stream.messages
            guard let second = all.indices.dropFirst().first(where: { all[$0].format != nil }) else { return false }
            return all[second...].contains { $0.packets != nil }
        }, "a second AUDIO_FORMAT, then packets")
        let all = stream.messages
        if let second = all.indices.dropFirst().first(where: { all[$0].format != nil }) {
            #expect(all[second].format == format, "the same format, resent")
            #expect(all[second...].compactMap(\.packets).allSatisfy { $0.epoch == format.epoch })
        }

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
    }

    /// A known type whose body doesn't parse is a peer bug on a reliable stream: nothing more of that stream is heard
    /// until it resets. A type this build doesn't know is skipped.
    @Test func audio_aBadBodyStopsTheStreamUntilItResets() throws {
        let queue = DispatchQueue(label: "test.engine.bad-audio")
        let playback = RecordingPlayback()
        let viewer = DarkoViewerSession(fidelityMode: .hybridAuto, playback: playback)
        let pair = queue.sync { DarkoPair(queue: queue, width: 64, height: 64, video: false) }
        viewer.attach(engine: pair.viewer, queue: queue)
        let packets = AudioStreamMessage.packets(AudioPacketsMessage(epoch: 1, seq: 0, segmentStart: true, captureUS: 1,
                                                                     packets: [Data([1])]))
        func frame(type: UInt8, body: [UInt8]) throws -> Data { try #require(DarkoStream.encodeTLV(type: type, body: Data(body))) }
        viewer.receiveDarkoStream(try frame(type: 0x7F, body: [1, 2]) + packets.framed(), arrivalUS: 1)
        #expect(playback.messages == [packets], "a newer Host's type is skipped")
        viewer.receiveDarkoStream(try frame(type: AudioStreamMessage.typePackets, body: [1, 2, 3]) + packets.framed(),
                                  arrivalUS: 2)
        viewer.receiveDarkoStream(try packets.framed(), arrivalUS: 3)
        #expect(playback.messages == [packets], "nothing after the bad body")
        viewer.darkoStreamDidReset()
        viewer.receiveDarkoStream(try packets.framed(), arrivalUS: 4)
        #expect(playback.messages == [packets, packets])
        viewer.detach()
    }

    // MARK: Bandwidth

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

        // Compressed: a 1.5 Mbit/s (187 500 B/s) tile cap.
        viewer.fidelityMode = .compressed
        #expect(await waitUntil(pair, stepMS: 1) { host.fidelity.mode == .compressed })
        #expect(queue.sync { pair.host.rateLimit } == .capped(bytesPerSecond: 187_500))

        /// What `HostController.bandwidthLimitMbit`'s setter does (its engine update, queued first), then the bridge.
        func hostSetsBandwidth(_ limit: RateLimit) -> RateLimit {
            queue.async { pair.host.rateLimit = limit }
            host.baseRateLimitChanged(limit)
            return queue.sync { pair.host.rateLimit }
        }
        #expect(hostSetsBandwidth(.megabits(25)) == .capped(bytesPerSecond: 187_500), "25 Mbit/s: the tile cap is stricter")
        #expect(hostSetsBandwidth(.capped(bytesPerSecond: 50_000)) == .capped(bytesPerSecond: 50_000),
                "a base under the tile cap wins")
        #expect(hostSetsBandwidth(.auto) == .capped(bytesPerSecond: 187_500), "Auto: the tile cap alone")

        // The new base outlives the mode: Hybrid has no tile cap, so the engine runs at the Host's setting.
        #expect(hostSetsBandwidth(.megabits(50)) == .capped(bytesPerSecond: 187_500))
        viewer.fidelityMode = .hybridAuto
        #expect(await waitUntil(pair, stepMS: 1) { host.fidelity.mode == .hybridAuto })
        #expect(queue.sync { pair.host.rateLimit } == .megabits(50))
        viewer.detach()
        host.sessionEnded()
    }

    // MARK: What the Host captures the sound of

    @Test func audioSourcePolicy_rules() {
        let viewers = AudioSourcePolicy.knownViewerBundleIDs
        #expect(viewers == ["com.kmedved.darko-display.viewer", "app.glassact.viewer"])
        let decide = AudioSourcePolicy.decide

        // Off.
        let off = decide(AudioSourceInputs(enabled: false, windowID: 7, appPID: 42, sharedDisplayID: 1))
        #expect(off.key == nil && off.status == .off && !off.hasSound && off.problem.isEmpty)

        // The whole Mac, on the shared physical display.
        let desktop = decide(AudioSourceInputs(enabled: true, sharedDisplayID: 1))
        #expect(desktop.key == .desktop(display: 1) && desktop.status == .starting && desktop.hasSound)
        #expect(desktop.excludedBundleIDs == viewers && desktop.avoidingDisplayIDs.isEmpty,
                "the Viewer apps are left out of every whole-Mac capture")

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
        // The window's app unknown: no sound at all, never the whole Mac's (every other app's).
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
        #expect(onVirtual.avoidingDisplayIDs == [9])
        let appOnVirtual = decide(AudioSourceInputs(enabled: true, windowID: 7, appPID: 42, appName: "Notes",
                                                    sharedDisplayID: 9, virtualDisplayID: 9))
        #expect(appOnVirtual.key == .app(pid: 42, display: 0, name: "Notes"))
        #expect(appOnVirtual.avoidingDisplayIDs == [9])
        let besideVirtual = decide(AudioSourceInputs(enabled: true, sharedDisplayID: 1, virtualDisplayID: 9))
        #expect(besideVirtual.key == .desktop(display: 1) && besideVirtual.avoidingDisplayIDs == [9])

        // The lock, and agents.
        let locked = decide(AudioSourceInputs(enabled: true, sharedDisplayID: 1, isScreenLocked: true))
        #expect(locked.key == nil && locked.status == .locked && !locked.problem.isEmpty)
        let agent = decide(AudioSourceInputs(enabled: true, sharedDisplayID: 1, isAgentPeer: true))
        #expect(agent.key == nil && agent.status == .off && !agent.problem.isEmpty)
        let lockedAgent = decide(AudioSourceInputs(enabled: true, isScreenLocked: true, isAgentPeer: true))
        #expect(lockedAgent.status == .off, "an agent never gets sound, locked or not")

        // The Viewers left out.
        #expect(AudioSourcePolicy.viewerBundleIDs(hostBundleID: "app.darko.host") == viewers.union(["app.darko.viewer"]))
        #expect(AudioSourcePolicy.viewerBundleIDs(hostBundleID: "com.kmedved.darko-display.host") == viewers)
        #expect(AudioSourcePolicy.viewerBundleIDs(hostBundleID: nil) == viewers)
    }

    /// One window shared, its app not known yet. The Host captures nothing (never the whole Mac, every
    /// other app's sound), says so, looks the window's owner up again, and captures that app once it is known.
    @Test func singleWindow_unknownApp_noSoundUntilItsAppIsKnown() async {
        let queue = DispatchQueue(label: "test.engine.window-audio")
        let pair = queue.sync { DarkoPair(queue: queue, width: 320, height: 240, video: false) }
        let stream = TestDarkoStream()
        let owners = WindowOwners()
        let made = Log<AudioKey>()
        var options = DarkoHostSession.Options.forTests
        options.windowOwnerRetrySeconds = 0.05
        let host = DarkoHostSession(encodeQueue: queue, options: options, makeAudioSource: { key, _, queue in
            made.append(key)
            guard case .app = key else { return .failed("unexpected source \(key)") }
            return .source(ToneSource(queue: queue), line: "Audio: the window's app (test).")
        }, windowOwner: { owners.lookup($0) })
        host.sessionBegan(darkoStream: stream, peer: DarkoPeer())
        queue.sync { host.configure(engine: pair.host, darkoStream: stream) { _ in } }
        host.captureTargetChanged(windowID: 7, sharedDisplayID: 1, virtualDisplayID: nil)
        let viewer = DarkoViewerSession(fidelityMode: .hybridAuto, audioEnabled: true, playback: RecordingPlayback())
        viewer.attach(engine: pair.viewer, queue: queue)
        queue.sync { pair.start() }

        #expect(await waitUntil(pair) { viewer.audioState?.status == .off }, "AUDIO_STATE: off while the window's app is unknown")
        #expect(viewer.audioState?.problem.isEmpty == false)
        #expect(host.audioState?.status == .off)
        let lookupsBefore = owners.lookups
        try? await Task.sleep(for: .milliseconds(300))
        await drainMain()
        #expect(made.all.isEmpty, "nothing captured: never the whole Mac (\(made.all))")
        #expect(owners.lookups > lookupsBefore, "the window's owner is looked up again")

        owners.set(7, owner: (pid: 42, name: "Safari"))
        #expect(await waitUntil(pair, timeout: 20) { viewer.audioState?.status == .capturing }, "the app's sound once its app is known")
        #expect(made.all == [.app(pid: 42, display: 1, name: "Safari")])
        let lookupsAtCapture = owners.lookups
        try? await Task.sleep(for: .milliseconds(200))
        await drainMain()
        #expect(owners.lookups == lookupsAtCapture, "no more lookups once the app is known")
        viewer.detach()
        host.sessionEnded()
    }

    /// The first dial in Strict Lossless to a Host not seen before offers video (it may be a darko Host);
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
        #expect(await waitUntil(second) { !viewer.shouldHidePictureUntilExactKeyframe }, "the first lossless keyframe reveals the picture")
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
        #expect(await waitFor(timeout: 5) { !stuck.shouldHidePictureUntilExactKeyframe }, "past the grace the picture shows, best effort")
        #expect(!stuck.awaitingTileOnlyReconnect && !stuck.shouldBlockInput)
        stuck.detach()
    }

    /// A live switch from Hybrid to Compressed with automatic parameters caps video and tiles (and scales
    /// the capture), and sends QUALITY with smooth motion at once; back to Hybrid restores the balanced QUALITY. A
    /// Viewer that sends zeros in Compressed gets the same caps from the Host.
    @Test func liveSwitch_hybridToCompressed_capsAndSmoothMotion() async {
        let defaults = CompressedParams.default
        let queue = DispatchQueue(label: "test.engine.compressed-quality")
        let pair = queue.sync { DarkoPair(queue: queue, width: 320, height: 240, video: true) }
        let scales = ScaleRequests()
        let stream = TestDarkoStream()
        let host = hostSession(for: pair, stream: stream, scales: scales)
        let viewer = DarkoViewerSession(fidelityMode: .hybridAuto, audioEnabled: false, playback: RecordingPlayback())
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
        #expect(await waitUntil(pair, stepMS: 1) { host.fidelity.mode == .compressed })
        #expect(host.fidelity.params == defaults, "non-zero ceilings, not unlimited")
        #expect(queue.sync { pair.host.videoBitrateCeiling } == Int(defaults.maxVideoKbps) * 1000)
        #expect(queue.sync { pair.host.rateLimit } == .capped(bytesPerSecond: Int(defaults.maxTileKbps) * 125))
        #expect(await waitUntil(pair) { qualities().last?.pref == 2 }, "QUALITY with smooth motion, live")
        #expect(qualities().count == 1 && qualities().last?.floor == 0)
        #expect(viewer.qualityInForce == DarkoViewerSession.QualityPrefs(floor: 0, motionPreference: 2))
        let policy = queue.sync { pair.viewer.initialQualityPolicy }
        #expect(policy?.floor == 0 && policy?.preferSharpness == false && policy?.preferSmoothness == true,
                "a re-HELLO repeats it")
        await drainMain()
        #expect(scales.requests.last == Int(defaults.captureScalePct), "the Host is asked for the default scale")

        // → Hybrid: the balanced QUALITY again, no caps.
        viewer.fidelityMode = .hybridAuto
        #expect(await waitUntil(pair, stepMS: 1) { host.fidelity.mode == .hybridAuto })
        let balanced = await waitUntil(pair) { qualities().count == 2 }
        #expect(balanced)
        #expect(qualities().last.map { $0.floor == 0 && $0.pref == 0 } == true)
        #expect(viewer.qualityInForce == .balanced)
        #expect(queue.sync { pair.host.videoBitrateCeiling } == nil)

        // A Viewer that sends Compressed with zeros or caps of its own: the Host fills in what it left automatic.
        let zeros = DarkoExtMessage.fidelitySet(DarkoFidelitySet(mode: .compressed, params: .automatic))
        queue.sync { pair.viewer.sendDarkoExtension(sub: zeros.sub, body: zeros.encodePayload()) }
        #expect(await waitUntil(pair, stepMS: 1) { host.fidelity.mode == .compressed })
        #expect(host.fidelity.params == defaults)
        #expect(queue.sync { pair.host.videoBitrateCeiling } == Int(defaults.maxVideoKbps) * 1000)
        let chosen = DarkoExtMessage.fidelitySet(DarkoFidelitySet(mode: .compressed,
                                                                  params: CompressedParams(maxVideoKbps: 2000)))
        queue.sync { pair.viewer.sendDarkoExtension(sub: chosen.sub, body: chosen.encodePayload()) }
        #expect(await waitUntil(pair, stepMS: 1) { host.fidelity.params.maxVideoKbps == 2000 })
        #expect(host.fidelity.params.maxTileKbps == defaults.maxTileKbps)
        viewer.detach()
        host.sessionEnded()
    }
}

// MARK: - Helpers

/// Window owners for a Host session's `windowOwner` lookup, and how often it was asked.
private final class WindowOwners: Sendable {
    private let state = OSAllocatedUnfairLock<(owners: [UInt32: (pid: pid_t, name: String)], lookups: Int)>(
        initialState: ([:], 0))

    func set(_ windowID: UInt32, owner: (pid: pid_t, name: String)) { state.withLock { $0.owners[windowID] = owner } }

    func lookup(_ windowID: UInt32) -> (pid: pid_t, name: String)? {
        state.withLock { s in
            s.lookups += 1
            return s.owners[windowID]
        }
    }

    var lookups: Int { state.withLock { $0.lookups } }
}
