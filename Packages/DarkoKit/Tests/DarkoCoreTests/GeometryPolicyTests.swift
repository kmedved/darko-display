import CoreGraphics
import DarkoCore
import Foundation
import Testing

@Suite("Source × View geometry policy")
struct GeometryPolicyTests {
    static let fold = CGRect(x: 0, y: 455.5, width: 669, height: 40)
    static let layouts: [ClientLayout] = [
        .pad, .phonePortrait, .phoneLandscape, .duoFlatPortrait, .duoFlatLandscape,
        .duoLaptop(fold: fold), .duoBook(fold: CGRect(x: 455.5, y: 0, width: 40, height: 669)), .duoCover,
    ]
    static let sources: [SourceSelection] = [
        .display(.fitted(aa: 1.0)), .display(.fitted(aa: 0.75)), .display(.fitted(aa: 1.5)),
        .display(.physical(displayID: nil, sizing: .scaleToFit)), .display(.physical(displayID: 7, sizing: .native)),
        .display(.physical(displayID: 3, sizing: .scaleToFit)), .window(id: nil), .window(id: 42),
    ]
    static let pane = CGSize(width: 669, height: 951)

    private static let vd = GeometryRequest.Mode.virtualDisplay

    /// Every Source × View × ClientLayout cell, with and without Strict Lossless.
    @Test func everyCell() {
        for layout in Self.layouts {
            for source in Self.sources {
                for view in ViewMode.allCases {
                    for strict in [false, true] {
                        let r = GeometryPolicy.request(source: source, view: view, pane: Self.pane, layout: layout,
                                                       strictLossless: strict)
                        let label = "\(layout) \(source) \(view) strict=\(strict)"
                        if layout == .duoCover {
                            #expect(r == nil, "cover freeze: \(label)")
                            continue
                        }
                        switch source {
                        case .window:
                            #expect(r == nil, "\(label)")
                        case let .display(.fitted(aa)):
                            if view == .followPointer {
                                // Follow Pointer isn't allowed on .fitted: it becomes Scale (Native in Strict).
                                #expect(r == (strict ? .native : .standardScale), "\(label)")
                            } else {
                                let w = Int((669 / aa).rounded()), h = min(4096, Int((951 / aa).rounded()))
                                #expect(r == GeometryRequest(mode: Self.vd, w: w, h: h, scale: 2), "\(label)")
                            }
                        case let .display(.physical(_, sizing)):
                            #expect(r == (sizing == .native || strict ? .native : .standardScale), "\(label)")
                        }
                        if let r {
                            #expect(GeometryPolicy.allowedModes(strictLossless: strict).contains(r.mode), "\(label)")
                            #expect(r.mode != GeometryRequest.Mode.clientResolution, "\(label)")
                        }
                    }
                }
            }
        }
    }

    @Test func coverAlwaysFreezes() {
        for source in Self.sources {
            for view in ViewMode.allCases {
                #expect(GeometryPolicy.request(source: source, view: view, pane: CGSize(width: 466, height: 678),
                                               layout: .duoCover) == nil)
            }
        }
    }

    @Test func fittedValues() {
        let duo = GeometryPolicy.request(source: .display(.fitted(aa: 0.75)), view: .fit, pane: Self.pane,
                                         layout: .duoFlatPortrait)
        #expect(duo == GeometryRequest(mode: 4, w: 892, h: 1268, scale: 2))
        let pad = GeometryPolicy.request(source: .display(.fitted(aa: 1.0)), view: .fit,
                                         pane: CGSize(width: 1376, height: 1032), layout: .pad)
        #expect(pad == GeometryRequest(mode: 4, w: 1376, h: 1032, scale: 2))
        let big = GeometryPolicy.request(source: .display(.fitted(aa: 1.5)), view: .fit,
                                         pane: CGSize(width: 1376.4, height: 1032), layout: .pad)
        #expect(big == GeometryRequest(mode: 4, w: 918, h: 688, scale: 2))
    }

    @Test func fittedClampsAtConstantScaleTwo() {
        // Tiny pane: 320 × 200 floor.
        #expect(GeometryPolicy.fitted(pane: CGSize(width: 100, height: 50), aa: 1.0)
                == GeometryRequest(mode: 4, w: 320, h: 200, scale: 2))
        // Huge pane at 0.5: 4096 ceiling (8192 ÷ 2).
        #expect(GeometryPolicy.fitted(pane: CGSize(width: 2752, height: 2064), aa: 0.5)
                == GeometryRequest(mode: 4, w: 4096, h: 4096, scale: 2))
        #expect(GeometryPolicy.fitted(pane: CGSize(width: 1e12, height: 1e12), aa: 0.5)
                == GeometryRequest(mode: 4, w: 4096, h: 4096, scale: 2))
        // Every detent keeps scale 2 (an in-place resize on the Mac).
        for aa in AaScale.detents {
            #expect(GeometryPolicy.fitted(pane: Self.pane, aa: aa)?.scale == 2)
        }
        // Nonsense Aa falls back to 1×; an unmeasured pane sends nothing.
        #expect(GeometryPolicy.fitted(pane: Self.pane, aa: 0) == GeometryRequest(mode: 4, w: 669, h: 951, scale: 2))
        #expect(GeometryPolicy.fitted(pane: Self.pane, aa: .nan) == GeometryRequest(mode: 4, w: 669, h: 951, scale: 2))
        #expect(GeometryPolicy.fitted(pane: .zero, aa: 1) == nil)
        #expect(GeometryPolicy.fitted(pane: CGSize(width: CGFloat.infinity, height: 10), aa: 1) == nil)
    }

    @Test func strictLosslessNeverAsksForScale() {
        let r = GeometryPolicy.request(source: .display(.physical(displayID: nil, sizing: .scaleToFit)),
                                       view: .followPointer, pane: Self.pane, layout: .phonePortrait,
                                       strictLossless: true)
        #expect(r == .native)
        #expect(r?.canResizeLive == false)
        #expect(!GeometryPolicy.allowedModes(strictLossless: true).contains(GeometryRequest.Mode.scale))
        #expect(GeometryPolicy.allowedModes(strictLossless: false).contains(GeometryRequest.Mode.scale))
        // The virtual display is lossless-safe and stays.
        #expect(GeometryPolicy.request(source: .display(.fitted(aa: 1)), view: .fit, pane: Self.pane, layout: .pad,
                                       strictLossless: true)?.mode == 4)
    }

    @Test func standardRequests() {
        #expect(GeometryRequest.standardScale == GeometryRequest(mode: 2, w: 1920, h: 1080, scale: 1))
        #expect(GeometryRequest.standardScale.canResizeLive)
        #expect(GeometryRequest(mode: 4, w: 1, h: 1, scale: 2).canResizeLive)
        #expect(!GeometryRequest.native.canResizeLive)
    }

    // MARK: Source × View rules

    @Test func followPointerOnFittedSwitchesSourceToScale() {
        let s = SourceViewRules.choosingView(.followPointer, source: .display(.fitted(aa: 0.75)))
        #expect(s == .display(.physical(displayID: nil, sizing: .scaleToFit)))
        #expect(!SourceViewRules.isAllowed(source: .display(.fitted(aa: 1)), view: .followPointer))
        // Fit keeps .fitted; other sources are untouched by either View.
        #expect(SourceViewRules.choosingView(.fit, source: .display(.fitted(aa: 1))) == .display(.fitted(aa: 1)))
        let physical = SourceSelection.display(.physical(displayID: 2, sizing: .native))
        #expect(SourceViewRules.choosingView(.followPointer, source: physical) == physical)
        #expect(SourceViewRules.choosingView(.followPointer, source: .window(id: 9)) == .window(id: 9))
    }

    @Test func pickingAMonitor() {
        #expect(SourceViewRules.pickingMonitor(5, source: .display(.fitted(aa: 1)))
                == .display(.physical(displayID: 5, sizing: .scaleToFit)))
        #expect(SourceViewRules.pickingMonitor(5, source: .display(.physical(displayID: 1, sizing: .native)))
                == .display(.physical(displayID: 5, sizing: .native)))
        #expect(SourceViewRules.pickingMonitor(5, source: .window(id: 3))
                == .display(.physical(displayID: 5, sizing: .scaleToFit)))
        #expect(SourceViewRules.monitorPickerAvailable(source: .display(.physical(displayID: nil, sizing: .native))))
        #expect(!SourceViewRules.monitorPickerAvailable(source: .display(.fitted(aa: 1))))
        #expect(!SourceViewRules.monitorPickerAvailable(source: .window(id: nil)))
    }

    @Test func aaAvailability() {
        #expect(SourceViewRules.aaEnabled(source: .display(.fitted(aa: 1)), hostSupportsVirtualDisplay: true))
        #expect(!SourceViewRules.aaEnabled(source: .display(.fitted(aa: 1)), hostSupportsVirtualDisplay: false))
        #expect(!SourceViewRules.aaEnabled(source: .window(id: 1), hostSupportsVirtualDisplay: true))
        #expect(!SourceViewRules.aaEnabled(source: .display(.physical(displayID: nil, sizing: .scaleToFit)),
                                           hostSupportsVirtualDisplay: true))
    }

    @Test func defaultsPerLayout() {
        #expect(SourceViewRules.defaults(for: .pad).source == .display(.fitted(aa: 1.0)))
        #expect(SourceViewRules.defaults(for: .pad).view == .fit)
        #expect(SourceViewRules.defaults(for: .duoFlatPortrait).source == .display(.fitted(aa: 0.75)))
        #expect(SourceViewRules.defaults(for: .duoLaptop(fold: Self.fold)).source == .display(.fitted(aa: 0.75)))
        let phone = SourceViewRules.defaults(for: .phonePortrait)
        #expect(phone.source == .display(.physical(displayID: nil, sizing: .scaleToFit)))
        #expect(phone.view == .followPointer)
        #expect(GeometryPolicy.request(source: phone.source, view: phone.view, pane: CGSize(width: 402, height: 402),
                                       layout: .phonePortrait) == .standardScale)
    }

    @Test func aaDetents() {
        #expect(AaScale.detents == [0.5, 0.75, 1.0, 1.25, 1.5])
        #expect(AaScale.snapped(0.8) == 0.75)
        #expect(AaScale.snapped(9) == 1.5)
        #expect(AaScale.snapped(-1) == 1.0)
        #expect(AaScale.step(from: 1.0, by: 1) == 1.25)
        #expect(AaScale.step(from: 1.5, by: 1) == 1.5)
        #expect(AaScale.step(from: 0.5, by: -1) == 0.5)
        #expect(AaScale.defaultValue(for: .pad) == 1.0)
        #expect(AaScale.defaultValue(for: .duoBook(fold: .zero)) == 0.75)
    }

    @Test func presentation() {
        #expect(PresentationMode.resolve(view: .fit, layout: .pad) == .fit(zoom: 1, pan: .zero))
        #expect(PresentationMode.resolve(view: .followPointer, layout: .phonePortrait) == .follow(zoom: 2))
        let spot = CGPoint(x: 727, y: 105)
        #expect(PresentationMode.resolve(view: .followPointer, layout: .duoCover, coverOrigin: spot)
                == .coverDialog(origin: spot, vertical: true))
    }

    @Test func edgeCrossingOnlyOnAPhysicalDisplayOffTheCover() {
        let physical = SourceSelection.display(.physical(displayID: 2, sizing: .scaleToFit))
        let native = SourceSelection.display(.physical(displayID: nil, sizing: .native))
        for layout in [ClientLayout.pad, .phonePortrait, .duoFlatPortrait, .duoBook(fold: .zero)] {
            #expect(SourceViewRules.edgeCrossingAvailable(source: physical, layout: layout))
            #expect(SourceViewRules.edgeCrossingAvailable(source: native, layout: layout))
            #expect(!SourceViewRules.edgeCrossingAvailable(source: .display(.fitted(aa: 1)), layout: layout))
            #expect(!SourceViewRules.edgeCrossingAvailable(source: .window(id: 7), layout: layout))
            #expect(!SourceViewRules.edgeCrossingAvailable(source: .window(id: nil), layout: layout))
        }
        #expect(!SourceViewRules.edgeCrossingAvailable(source: physical, layout: .duoCover))
    }

    @Test func aaWithPerWindowAa() {
        func aa(_ s: SourceSelection, vd: Bool, win: Bool) -> Bool {
            SourceViewRules.aaEnabled(source: s, hostSupportsVirtualDisplay: vd, hostSupportsWindowAa: win)
        }
        let fitted = SourceSelection.display(.fitted(aa: 0.75))
        #expect(aa(fitted, vd: true, win: false))
        #expect(!aa(fitted, vd: false, win: true)) // window Aa doesn't make a virtual display
        #expect(aa(.window(id: 42), vd: false, win: true))
        #expect(!aa(.window(id: 42), vd: true, win: false))
        #expect(!aa(.window(id: nil), vd: true, win: true)) // still picking: nothing to size
        let physical = SourceSelection.display(.physical(displayID: nil, sizing: .scaleToFit))
        #expect(!aa(physical, vd: true, win: true))
        // The two-argument form is unchanged.
        #expect(SourceViewRules.aaEnabled(source: fitted, hostSupportsVirtualDisplay: true))
        #expect(!SourceViewRules.aaEnabled(source: .window(id: 42), hostSupportsVirtualDisplay: true))
    }

    @Test func sourceSelectionIsCodable() throws {
        for s in Self.sources {
            let data = try JSONEncoderBox.encode(s)
            #expect(try JSONEncoderBox.decode(SourceSelection.self, from: data) == s)
        }
    }
}

enum JSONEncoderBox {
    static func encode<T: Encodable>(_ v: T) throws -> Data { try JSONEncoder().encode(v) }
    static func decode<T: Decodable>(_ t: T.Type, from d: Data) throws -> T { try JSONDecoder().decode(t, from: d) }
}
