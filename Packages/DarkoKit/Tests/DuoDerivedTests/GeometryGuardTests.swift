import CoreGraphics
@testable import DarkoCore
import DuoDerived
import Testing

@MainActor
final class RecordingGeometrySink: GeometrySink {
    enum Call: Equatable { case handshake(GeometryRequest), resize(GeometryRequest) }
    var calls: [Call] = []
    func setRequestedGeometry(mode: UInt8, widthPoints: Int, heightPoints: Int, scale: Int) {
        calls.append(.handshake(GeometryRequest(mode: mode, w: widthPoints, h: heightPoints, scale: scale)))
    }
    func requestResize(mode: UInt8, widthPoints: Int, heightPoints: Int, scale: Int) {
        calls.append(.resize(GeometryRequest(mode: mode, w: widthPoints, h: heightPoints, scale: scale)))
    }
}

@Suite("GeometryGuard") @MainActor
struct GeometryGuardTests {
    let sink = RecordingGeometrySink()
    let guardian: GeometryGuard
    let pane = CGSize(width: 669, height: 951)

    init() { guardian = GeometryGuard(sink: sink) }

    @Test func allowedModesPerSource() {
        #expect(GeometryGuard.allowedModes(for: .display(.fitted(aa: 1)), strictLossless: false) == [4])
        #expect(GeometryGuard.allowedModes(for: .display(.physical(displayID: nil, sizing: .scaleToFit)),
                                           strictLossless: false) == [2, 3])
        #expect(GeometryGuard.allowedModes(for: .display(.physical(displayID: nil, sizing: .scaleToFit)),
                                           strictLossless: true) == [3])
        #expect(GeometryGuard.allowedModes(for: .window(id: 1), strictLossless: false).isEmpty)
        // Client Resolution can never leave the app.
        for source in [SourceSelection.display(.fitted(aa: 1)), .display(.physical(displayID: 1, sizing: .native)),
                       .window(id: nil)] {
            #expect(!GeometryGuard.isAllowed(1, source: source, strictLossless: false))
        }
    }

    @Test func handshakeThenResizeWithDedupe() {
        let fitted = SourceSelection.display(.fitted(aa: 0.75))
        let first = guardian.update(source: fitted, view: .fit, pane: pane, layout: .duoFlatPortrait,
                                    strictLossless: false)
        let expected = GeometryRequest(mode: 4, w: 892, h: 1268, scale: 2)
        #expect(first == .sentHandshake(expected))
        #expect(guardian.update(source: fitted, view: .fit, pane: pane, layout: .duoFlatPortrait,
                                strictLossless: false) == .unchanged)
        guardian.sessionStarted()
        let laptop = guardian.update(source: .display(.fitted(aa: 1.0)), view: .fit, pane: pane,
                                     layout: .duoFlatPortrait, strictLossless: false)
        #expect(laptop == .sentResize(GeometryRequest(mode: 4, w: 669, h: 951, scale: 2)))
        // Folding to the cover freezes: nothing goes out.
        #expect(guardian.update(source: fitted, view: .fit, pane: CGSize(width: 466, height: 678), layout: .duoCover,
                                strictLossless: false) == .nothingToSend)
        #expect(sink.calls == [.handshake(expected), .resize(GeometryRequest(mode: 4, w: 669, h: 951, scale: 2))])
        // A new connection starts over with handshake geometry.
        guardian.beginSession()
        #expect(guardian.update(source: fitted, view: .fit, pane: pane, layout: .duoFlatPortrait,
                                strictLossless: false) == .sentHandshake(expected))
    }

    @Test func refusesWhatTheSourceDoesNotAllow() {
        #expect(guardian.submit(GeometryRequest(mode: 1, w: 1, h: 1, scale: 1), source: .display(.fitted(aa: 1)),
                                strictLossless: false) == .refused)
        #expect(guardian.submit(.standardScale, source: .display(.physical(displayID: nil, sizing: .scaleToFit)),
                                strictLossless: true) == .refused)
        #expect(guardian.submit(.standardScale, source: .window(id: 3), strictLossless: false) == .refused)
        #expect(sink.calls.isEmpty)
    }

    @Test func nativeCannotBeAResize() {
        let physical = SourceSelection.display(.physical(displayID: nil, sizing: .scaleToFit))
        #expect(guardian.update(source: physical, view: .followPointer, pane: pane, layout: .phonePortrait,
                                strictLossless: false) == .sentHandshake(.standardScale))
        guardian.sessionStarted()
        // Switching to Strict mid-session needs Native, which only rides HELLO_OK.
        #expect(guardian.update(source: physical, view: .followPointer, pane: pane, layout: .phonePortrait,
                                strictLossless: true) == .needsReconnect(.native))
        #expect(sink.calls == [.handshake(.standardScale)])
    }

    @Test func followPointerOnFittedIsNormalisedBeforeTheGuard() {
        let r = guardian.update(source: .display(.fitted(aa: 1)), view: .followPointer, pane: pane, layout: .pad,
                                strictLossless: false)
        #expect(r == .sentHandshake(.standardScale))
    }
}
