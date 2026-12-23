import CoreGraphics
import DarkoCore
import Testing

@Suite("Client layout resolver")
struct ClientLayoutTests {
    static let inner = CGSize(width: 669, height: 951)
    static let innerSideways = CGSize(width: 951, height: 669)
    static let cover = CGSize(width: 466, height: 678)

    @Test func deviceForm() {
        #expect(ClientLayoutResolver.deviceForm(isPad: true, hingeReported: true, knownDuo: true) == .pad)
        #expect(ClientLayoutResolver.deviceForm(isPad: false, hingeReported: true, knownDuo: false) == .duo)
        #expect(ClientLayoutResolver.deviceForm(isPad: false, hingeReported: false, knownDuo: true) == .duo)
        #expect(ClientLayoutResolver.deviceForm(isPad: false, hingeReported: false, knownDuo: false) == .phone)
    }

    @Test func padAndPhone() {
        for pose in PostureInput.Pose.allCases {
            let p = PostureInput(pose: pose)
            #expect(ClientLayoutResolver.resolve(form: .pad, posture: p, size: Self.inner,
                                                 horizontalSizeClass: .regular) == .pad)
            #expect(ClientLayoutResolver.resolve(form: .phone, posture: p, size: CGSize(width: 402, height: 874),
                                                 horizontalSizeClass: .compact) == .phonePortrait)
            #expect(ClientLayoutResolver.resolve(form: .phone, posture: p, size: CGSize(width: 874, height: 402),
                                                 horizontalSizeClass: .regular) == .phoneLandscape)
        }
    }

    @Test func duoPoses() {
        let band = CGRect(x: 0, y: 455.5, width: 669, height: 40)
        let vband = CGRect(x: 455.5, y: 0, width: 40, height: 669)
        func resolve(_ pose: PostureInput.Pose, _ size: CGSize, _ sc: LayoutSizeClass = .regular,
                     h: CGRect? = nil, v: CGRect? = nil) -> ClientLayout {
            ClientLayoutResolver.resolve(form: .duo, posture: PostureInput(pose: pose, horizontalBand: h,
                                                                           verticalBand: v),
                                         size: size, horizontalSizeClass: sc)
        }
        #expect(resolve(.closedUpright, Self.cover, .compact) == .duoCover)
        #expect(resolve(.closedSide, CGSize(width: 678, height: 466), .regular) == .duoCover)
        #expect(resolve(.laptop, Self.inner, h: band) == .duoLaptop(fold: band))
        #expect(resolve(.book, Self.innerSideways, v: vband) == .duoBook(fold: vband))
        #expect(resolve(.flatPortrait, Self.inner) == .duoFlatPortrait)
        #expect(resolve(.flatLandscape, Self.innerSideways) == .duoFlatLandscape)
        // Unknown pose: the size class and shape decide (the first frame, before a hinge report).
        #expect(resolve(.unknown, Self.cover, .compact) == .duoCover)
        #expect(resolve(.unknown, Self.inner, .regular) == .duoFlatPortrait)
        #expect(resolve(.unknown, Self.innerSideways, .regular) == .duoFlatLandscape)
        // No band from the reader: a centred 40 pt one.
        #expect(resolve(.laptop, Self.inner) == .duoLaptop(fold: CGRect(x: 0, y: 455.5, width: 669, height: 40)))
        #expect(resolve(.book, Self.innerSideways) == .duoBook(fold: CGRect(x: 455.5, y: 0, width: 40, height: 669)))
    }

    @Test func layoutProperties() {
        let laptop = ClientLayout.duoLaptop(fold: CGRect(x: 0, y: 1, width: 2, height: 3))
        #expect(laptop.kind == .duoLaptop)
        #expect(laptop.isDuoInner && !laptop.isCover)
        #expect(ClientLayout.duoCover.isCover && !ClientLayout.duoCover.isDuoInner)
        #expect(ClientLayout.phonePortrait.isPhone)
        #expect(!ClientLayout.pad.isPhone)
    }

    @Test func transitions() {
        let fitted = SourceSelection.display(.fitted(aa: 0.75))
        let scale = SourceSelection.display(.physical(displayID: nil, sizing: .scaleToFit))
        let laptopA = ClientLayout.duoLaptop(fold: CGRect(x: 0, y: 455, width: 669, height: 40))
        let laptopB = ClientLayout.duoLaptop(fold: CGRect(x: 0, y: 456, width: 669, height: 40))

        #expect(LayoutTransition.between(nil, .pad, source: fitted) == .none)
        #expect(LayoutTransition.between(.pad, .pad, source: fitted) == .none)

        let toCover = LayoutTransition.between(.duoFlatPortrait, .duoCover, source: fitted)
        #expect(toCover.releasesHeldInput && !toCover.resendsGeometryAfterSettle)

        let fromCover = LayoutTransition.between(.duoCover, laptopA, source: fitted)
        #expect(fromCover.releasesHeldInput && fromCover.resendsGeometryAfterSettle)

        let fromCoverScale = LayoutTransition.between(.duoCover, .duoFlatPortrait, source: scale)
        #expect(fromCoverScale.releasesHeldInput && !fromCoverScale.resendsGeometryAfterSettle)

        let flatToBook = LayoutTransition.between(.duoFlatPortrait, .duoBook(fold: .zero), source: fitted)
        #expect(flatToBook.releasesHeldInput && flatToBook.resendsGeometryAfterSettle)

        // A hinge report that only moves the fold: relayout, no input release.
        let settle = LayoutTransition.between(laptopA, laptopB, source: fitted)
        #expect(!settle.releasesHeldInput && settle.resendsGeometryAfterSettle)

        // Phone rotation with Scale: nothing to resend.
        let rotate = LayoutTransition.between(.phonePortrait, .phoneLandscape, source: scale)
        #expect(rotate.releasesHeldInput && !rotate.resendsGeometryAfterSettle)
        #expect(LayoutTransition.settleDelay == 0.5)
    }
}

@Suite("Fidelity modes and stock-host fallback")
struct FidelityTests {
    @Test func rawValues() {
        #expect(FidelityMode.hybridAuto.rawValue == 0)
        #expect(FidelityMode.strictLossless.rawValue == 1)
        #expect(FidelityMode.compressed.rawValue == 2)
        #expect(FidelityMode.default == .hybridAuto)
        #expect(FidelityStatus.applied.rawValue == 0 && FidelityStatus.notNow.rawValue == 1
                && FidelityStatus.partial.rawValue == 2)
    }

    @Test func stockFallbackMapping() {
        let hybrid = StockHostFallbackPolicy.fallback(for: .hybridAuto)
        #expect(hybrid.qualityFloor == 0 && hybrid.motionPreference == 0 && hybrid.offersVideo)

        let strict = StockHostFallbackPolicy.fallback(for: .strictLossless)
        #expect(strict.qualityFloor == 1) // QualityFloor.high
        #expect(strict.motionPreference == 1)
        #expect(!strict.offersVideo)

        let compressed = StockHostFallbackPolicy.fallback(for: .compressed)
        #expect(compressed.qualityFloor == 0 && compressed.motionPreference == 2 && compressed.offersVideo)
    }

    @Test func compressedParams() {
        #expect(CompressedParams(captureScalePct: 0).effectiveCaptureScalePct == 100)
        #expect(CompressedParams(captureScalePct: 100).effectiveCaptureScalePct == 100)
        #expect(CompressedParams(captureScalePct: 200).effectiveCaptureScalePct == 100)
        #expect(CompressedParams(captureScalePct: 10).effectiveCaptureScalePct == 50)
        #expect(CompressedParams(captureScalePct: 75).effectiveCaptureScalePct == 75)
        #expect(CompressedParams(captureScalePct: 75).captureScaleRequest == 75)
        #expect(CompressedParams.automatic.captureScaleRequest == nil)
    }

    /// Compressed's default carries real weak-link ceilings; `automatic` (all zeros) caps nothing.
    @Test func compressedDefaultCarriesWeakLinkCeilings() {
        let d = CompressedParams.default
        #expect(d == CompressedParams(maxVideoKbps: 3500, maxTileKbps: 1500, captureScalePct: 75, holdVideo: true))
        #expect(d.maxVideoKbps > 0 && d.maxTileKbps > 0 && d.captureScaleRequest == 75 && d != .automatic)
        let knobs = HostFidelityKnobs.knobs(for: DarkoFidelitySet(mode: .compressed, params: d))
        #expect(knobs.encoderCeilingKbps == 3500 && knobs.tileCapKbps == 1500)
        #expect(knobs.captureScalePct == 75 && knobs.holdVideo)

        // Explicit 0 (automatic: no cap) and 100 (native) still hold.
        let explicit = CompressedParams(maxVideoKbps: 0, maxTileKbps: 0, captureScalePct: 100)
        #expect(explicit.maxVideoKbps == 0 && explicit.maxTileKbps == 0 && explicit.captureScalePct == 100)
        #expect(explicit.captureScaleRequest == nil && CompressedParams.automatic.captureScaleRequest == nil)
        let unlimited = HostFidelityKnobs.knobs(for: DarkoFidelitySet(mode: .compressed, params: explicit))
        #expect(unlimited.encoderCeilingKbps == nil && unlimited.tileCapKbps == nil && unlimited.captureScalePct == nil)

        // What the Host makes of a Viewer's automatic caps: the default's, whatever was chosen kept.
        #expect(CompressedParams.automatic.filled == d)
        #expect(CompressedParams(maxVideoKbps: 2500, maxTileKbps: 0, captureScalePct: 100, holdVideo: true).filled
                == CompressedParams(maxVideoKbps: 2500, maxTileKbps: d.maxTileKbps, captureScalePct: 100, holdVideo: true),
                "a cap chosen stays; 100 % stays native")
    }

    @Test func hostKnobMap() {
        let hybrid = HostFidelityKnobs.knobs(for: DarkoFidelitySet(mode: .hybridAuto))
        #expect(!hybrid.videoSuppressed && hybrid.lossyFirstPaintEnabled && hybrid.allowsAutoScale)
        #expect(hybrid.overlayHandoff && hybrid.encoderCeilingKbps == nil && hybrid.captureScalePct == nil)

        let strict = HostFidelityKnobs.knobs(for: DarkoFidelitySet(mode: .strictLossless,
                                                                   params: CompressedParams(maxVideoKbps: 9,
                                                                                            captureScalePct: 60)))
        #expect(strict.videoSuppressed && !strict.lossyFirstPaintEnabled && !strict.allowsAutoScale)
        #expect(strict.restoresNativeCapture && strict.captureScalePct == nil && strict.encoderCeilingKbps == nil)

        let compressed = HostFidelityKnobs.knobs(for: DarkoFidelitySet(
            mode: .compressed, params: CompressedParams(maxVideoKbps: 2500, maxTileKbps: 0, captureScalePct: 75,
                                                        holdVideo: true)))
        #expect(!compressed.videoSuppressed && compressed.lossyFirstPaintEnabled && compressed.allowsAutoScale)
        #expect(!compressed.overlayHandoff && compressed.encoderCeilingKbps == 2500 && compressed.tileCapKbps == nil)
        #expect(compressed.captureScalePct == 75 && compressed.holdVideo)
    }

    @Test func macModifierMatchesGlassActKeyMap() {
        #expect(MacModifier.shift.rawValue == 1 && MacModifier.control.rawValue == 2)
        #expect(MacModifier.option.rawValue == 4 && MacModifier.command.rawValue == 8)
        #expect(MacModifier.function.rawValue == 16)
        #expect(MacModifier.order.compactMap(\.keyCode) == [59, 58, 56, 55, 63])
        #expect(([.command, .shift] as MacModifier).eventFlags == 0x0012_0000)
        #expect(([.command, .shift] as MacModifier).keyCode == nil)
        #expect(MacKeyFlags.arrow == 0x00A0_0000)
    }
}
