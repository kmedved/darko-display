import CoreGraphics
import DarkoCore
import DuoDerived
import Testing

@Suite("PictureFit")
struct PictureFitTests {
    let bounds = CGSize(width: 400, height: 400)

    @Test func fitIsCentredOnWholeDevicePixels() {
        let f = PictureFit.frame(canvasWidth: 1920, canvasHeight: 1080, in: bounds, screenScale: 3)
        #expect(abs(f.width - 400) < 1e-9 && abs(f.height - 225) < 1e-9)
        #expect(abs(f.minX) < 1e-9)
        #expect(abs((f.minY * 3).rounded() - f.minY * 3) < 1e-9) // on a device pixel
        #expect(abs(f.midY - 200) < 0.5)
        #expect(PictureFit.frame(canvasWidth: 0, canvasHeight: 1080, in: bounds, screenScale: 2) == .zero)
        #expect(PictureFit.frame(canvasWidth: 1920, canvasHeight: 1080, in: .zero, screenScale: 2) == .zero)
    }

    // 1600 × 900 in 400 × 400 fits at exactly 1/4, so the arithmetic below is exact.
    @Test func zoomOneOrLessIsTheFit() {
        let fit = PictureFit.frame(canvasWidth: 1600, canvasHeight: 900, in: bounds, screenScale: 2)
        #expect(fit == CGRect(x: 0, y: 87.5, width: 400, height: 225))
        let z = PictureFit.zoomed(canvasWidth: 1600, canvasHeight: 900, in: bounds, screenScale: 2, zoom: 1,
                                  pan: CGPoint(x: 50, y: 50))
        #expect(z.frame == fit && z.pan == .zero)
    }

    @Test func panIsClampedToTheEdges() {
        let zoom = PresentationMode.followZoom
        let far = PictureFit.zoomed(canvasWidth: 1600, canvasHeight: 900, in: bounds, screenScale: 2, zoom: zoom,
                                    pan: CGPoint(x: 10_000, y: 10_000))
        #expect(far.pan == CGPoint(x: 200, y: 25))
        #expect(far.frame == CGRect(x: 0, y: 0, width: 800, height: 450))
        let other = PictureFit.zoomed(canvasWidth: 1600, canvasHeight: 900, in: bounds, screenScale: 2, zoom: zoom,
                                      pan: CGPoint(x: -10_000, y: -10_000))
        #expect(other.frame == CGRect(x: -400, y: -50, width: 800, height: 450))
        // Wherever the pan, the zoomed picture covers the view: no black sliver at any edge.
        for px in stride(from: -300.0, through: 300, by: 37.3) {
            for py in stride(from: -60.0, through: 60, by: 11.1) {
                for canvas in [(1600, 900), (1920, 1080), (1512, 982)] {
                    let f = PictureFit.zoomed(canvasWidth: canvas.0, canvasHeight: canvas.1, in: bounds,
                                              screenScale: 3, zoom: zoom, pan: CGPoint(x: px, y: py)).frame
                    #expect(f.minX <= 0 && f.maxX >= bounds.width - 1e-9)
                    #expect(f.minY <= 0 && f.maxY >= bounds.height - 1e-9)
                }
            }
        }
    }

    @Test func centringPan() {
        let centre = PictureFit.pan(centring: 800, 450, canvasWidth: 1600, canvasHeight: 900, in: bounds,
                                    screenScale: 2, zoom: 2)
        #expect(centre == .zero)
        let corner = PictureFit.pan(centring: 0, 0, canvasWidth: 1600, canvasHeight: 900, in: bounds,
                                    screenScale: 2, zoom: 2)
        #expect(corner == CGPoint(x: 400, y: 225))
        // At the corner the clamp wins: the pointer leaves the centre, no empty area shows.
        let z = PictureFit.zoomed(canvasWidth: 1600, canvasHeight: 900, in: bounds, screenScale: 2, zoom: 2,
                                  pan: corner)
        #expect(z.frame.origin == .zero)
        #expect(PictureFit.pan(centring: 1, 1, canvasWidth: 0, canvasHeight: 0, in: bounds, screenScale: 2,
                               zoom: 2) == .zero)
    }

    @Test func presentedScale() {
        #expect(PictureFit.presentedScalePct(picture: CGRect(x: 0, y: 0, width: 960, height: 540), screenScale: 2,
                                             canvasWidth: 1920) == 100)
        #expect(PictureFit.presentedScalePct(picture: CGRect(x: 0, y: 0, width: 400, height: 225), screenScale: 3,
                                             canvasWidth: 1920) == 63)
        #expect(PictureFit.presentedScalePct(picture: .zero, screenScale: 3, canvasWidth: 1920) == 0)
    }
}

private func close(_ a: CGPoint, _ b: CGPoint, within e: CGFloat = 1e-9) -> Bool {
    abs(a.x - b.x) <= e && abs(a.y - b.y) <= e
}

@Suite("CoverWindow")
struct CoverWindowTests {
    let display = CGSize(width: 466, height: 678)
    let touchable = CGRect(x: 0, y: 59, width: 466, height: 585) // midY 351.5

    @Test func pixelsPerMacPoint() {
        #expect(CoverWindow.canvasPxPerMacPt(virtualDisplay: true) == 2)
        #expect(CoverWindow.canvasPxPerMacPt(virtualDisplay: false, pixelsPerPoint100: 200) == 2)
        #expect(CoverWindow.canvasPxPerMacPt(virtualDisplay: false, pixelsPerPoint100: 150) == 1.5)
        #expect(CoverWindow.canvasPxPerMacPt(virtualDisplay: false, pixelsPerPoint100: nil) == 1)
        #expect(CoverWindow.canvasPxPerMacPt(virtualDisplay: false, pixelsPerPoint100: 50) == 1)
    }

    @Test func dialogSpotAtOneX() {
        let mac = CoverWindow.macSize(gridWidth: 1920, gridHeight: 1080, fullWidth: nil, canvasPxPerMacPt: 1)
        #expect(mac == CGSize(width: 1920, height: 1080))
        let spot = CoverWindow.dialogSpot(mac: mac, display: display, touchable: touchable)
        #expect(close(spot, CGPoint(x: 727, y: 48.5)))
    }

    /// A 2× virtual display (3840 × 2160 canvas pixels for 1920 × 1080 Mac points) opens on the same spot and shows
    /// at 1:1: one Mac point per phone point.
    @Test func dialogSpotAtTwoXMatchesOneX() {
        let mac2x = CoverWindow.macSize(gridWidth: 3840, gridHeight: 2160, fullWidth: nil,
                                        canvasPxPerMacPt: CoverWindow.canvasPxPerMacPt(virtualDisplay: true))
        let spot2x = CoverWindow.dialogSpot(mac: mac2x, display: display, touchable: touchable)
        #expect(close(spot2x, CGPoint(x: 727, y: 48.5)))
        let frame = CoverWindow.pictureFrame(mac: mac2x, origin: spot2x, screenScale: 3)
        #expect(frame.size == CGSize(width: 1920, height: 1080))
        #expect(close(frame.origin, CGPoint(x: -727, y: -48.5), within: 1.0 / 3)) // on a device pixel at 3×
    }

    @Test func slowLinkShrinkUsesTheFullWidth() {
        let mac = CoverWindow.macSize(gridWidth: 960, gridHeight: 540, fullWidth: 1920, canvasPxPerMacPt: 1)
        #expect(mac == CGSize(width: 1920, height: 1080))
        let mac2x = CoverWindow.macSize(gridWidth: 1920, gridHeight: 1080, fullWidth: 3840, canvasPxPerMacPt: 2)
        #expect(mac2x == CGSize(width: 1920, height: 1080))
        #expect(CoverWindow.macSize(gridWidth: 0, gridHeight: 1, fullWidth: nil, canvasPxPerMacPt: 2) == .zero)
        // A nonsense scale is treated as 1.
        #expect(CoverWindow.macSize(gridWidth: 100, gridHeight: 50, fullWidth: nil, canvasPxPerMacPt: 0)
                == CGSize(width: 100, height: 50))
    }

    @Test func clampAndVertical() {
        let mac = CGSize(width: 1920, height: 1080)
        #expect(CoverWindow.clamp(CGPoint(x: -50, y: 5000), mac: mac, display: display) == CGPoint(x: 0, y: 402))
        // A Mac narrower than the display is centred.
        #expect(CoverWindow.clamp(CGPoint(x: 99, y: 0), mac: CGSize(width: 400, height: 1080), display: display).x
                == -33)
        let v = CoverWindow.verticalClamp(CGPoint(x: 0, y: 10_000), mac: mac, display: display, touchable: touchable)
        #expect(v == CGPoint(x: 727, y: 1080 - 644))
        let k = CoverWindow.verticalClamp(CGPoint(x: 0, y: 10_000), mac: mac, display: display, touchable: touchable,
                                          keyboardTop: 400)
        #expect(k.y == 680)
        #expect(CoverWindow.keepVisible(CGPoint(x: 0, y: 0), tapY: 500, keyboardTop: 400) == CGPoint(x: 0, y: 144))
        #expect(CoverWindow.keepVisible(CGPoint(x: 0, y: 0), tapY: 100, keyboardTop: 400) == .zero)
    }

    /// A shared window sized for the touchable area (372 pt beside the strip) sits in it, not under the strip; with the
    /// keyboard up its foot still comes above the keyboard, and it stays beside the strip. Anything wider is a screen.
    @Test func aWindowSizedForTheTouchableAreaSitsInIt() {
        let beside = CGRect(x: 0, y: 20, width: 372, height: 624)
        let window = beside.size
        let place = CGPoint(x: 0, y: -20)
        #expect(CoverWindow.dialogSpot(mac: window, display: display, touchable: beside) == place)
        #expect(CoverWindow.verticalClamp(CGPoint(x: 9, y: 99), mac: window, display: display, touchable: beside) == place)
        #expect(CoverWindow.verticalClamp(CGPoint(x: 0, y: 10_000), mac: window, display: display, touchable: beside,
                                          keyboardTop: 400) == CGPoint(x: 0, y: 224))
        let smaller = CoverWindow.dialogSpot(mac: CGSize(width: 300, height: 400), display: display, touchable: beside)
        #expect(smaller == CGPoint(x: -36, y: -132), "centred in it")
        let wide = CGSize(width: 460, height: 400)
        #expect(CoverWindow.dialogSpot(mac: wide, display: display, touchable: beside).x == -3, "centred on the display")
    }

    @Test func stripPlacement() {
        let free = CoverStripLayout.place(display: display, stripOnRight: true, keyboardTop: nil)
        #expect(free.arrangement == .twoGroups)
        #expect(free.frame.minY == 206 && free.frame.height == 218)
        let keyboard = CoverStripLayout.place(display: display, stripOnRight: true, keyboardTop: 400)
        #expect(keyboard.arrangement == .row)
        #expect(keyboard.frame.minY == 392 - CoverStripMetrics.width)
        let mid = CoverStripLayout.place(display: display, stripOnRight: true, keyboardTop: 420)
        #expect(mid.arrangement == .oneGroup)
        let regions = [CGRect(x: 380, y: 0, width: 80, height: 170)]
        #expect(CoverStripLayout.systemEnd(regions: regions, display: display, stripOnRight: true) == 170)
        #expect(CoverStripLayout.systemEnd(regions: [], display: display, stripOnRight: true) == 190)
        #expect(CoverStripLayout.bottomRegionTop(regions: [CGRect(x: 400, y: 600, width: 50, height: 50)],
                                                 display: display, stripOnRight: true) == 600)
    }
}
