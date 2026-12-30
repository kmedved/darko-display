// darko-display (MIT). A saved Mac's addresses (raced, each with its one pinned key) and settings, and the trackpad
// deck carrying on from a pointer the picture's touch put down.
import CoreGraphics
@testable import DarkoDisplay
import DarkoSync
import DuoDerived
import Foundation
import Testing

@MainActor
@Suite("Saved Macs' addresses and the deck's pointer", .serialized)
struct SavedHostAndPointerTests {
    static let fp = String(repeating: "ab", count: 32)
    static let lan = HostAddress(kind: .lan, host: "192.0.2.20") // TEST-NET: never on this Mac's link
    static let tailscale = HostAddress(kind: .tailscale, host: "100.101.102.103")
    static let magicDNS = HostAddress(kind: .magicDNS, host: "studio.tailnet.ts.net")

    // MARK: Saved addresses

    @Test("Open Mac respects the lock, reuses the chosen Mac and asks before switching")
    func openMacShortcut() async throws {
        let model = Fixtures.model()
        let (lock, auth) = Fixtures.lockedLock()
        let state = WindowState(directory: model.directory, appLock: SharedAppLock(lock: lock), makeModel: { _ in model })
        let other = String(repeating: "cd", count: 32)
        model.directory.recordConnection(fingerprint: Self.fp, name: "Studio", address: Self.lan, prefs: .empty)
        model.directory.recordConnection(fingerprint: other, name: "Mini",
                                         address: HostAddress(kind: .lan, host: "192.0.2.21"), prefs: .empty)
        let studio = MacEntity(try #require(model.directory.hosts.first { $0.fp == Self.fp }))
        let mini = MacEntity(try #require(model.directory.hosts.first { $0.fp == other }))
        defer { model.cancel() }

        state.openMac(studio)
        #expect(model.phase == .idle && model.controller == nil)
        auth.accepts = true
        await lock.unlock()
        model.setLocked(false)
        state.openMac(studio)
        let first = try #require(model.controller)
        #expect(model.dialPin == studio.id)
        #expect(state.preferredMac == [OpenMacIntent.identifier(studio.id)])
        model.phase = .inSession
        state.openMac(studio)
        #expect(model.controller === first && state.switchTarget == nil)
        state.openMac(mini)
        #expect(model.controller === first && state.switchTarget == mini)
        state.openMac(mini, switchConfirmed: true)
        #expect(model.controller !== first && model.dialPin == mini.id)
        #expect(state.switchTarget == nil)
    }

    @Test("A Mac saved at two addresses has them raced; at one, it is dialed at once; both pinned to its key")
    func twoAddressesAreRaced() {
        let model = Fixtures.model()
        model.setLocked(false)
        model.connect(to: HostRecordV1(fp: Self.fp, name: "Studio", addrs: [Self.lan], editedAt: Date()))
        #expect(model.controller != nil)
        #expect(model.dialPin == Self.fp)
        model.cancel()

        model.connect(to: HostRecordV1(fp: Self.fp, name: "Studio", addrs: [Self.lan, Self.tailscale], editedAt: Date()))
        #expect(model.controller == nil && model.phase == .connecting, "no address is dialed before one answers")
        #expect(model.dialPin == Self.fp)
        #expect(model.sessionName == "Studio")
        model.cancel()
        #expect(model.phase == .idle)
    }

    @Test("A dial that reached the Mac (its key seen, or its user deciding) stays at that address")
    func reachedAddressIsKept() {
        let model = Fixtures.model()
        model.setLocked(false)
        model.dialHook = { _, _ in true }
        model.connect(to: HostRecordV1(fp: Self.fp, name: "Studio", addrs: [Self.lan, Self.tailscale], editedAt: Date()))
        // A session lost at the LAN: the first redial goes back there.
        model.dialFailed(code: nil, presentedKey: Self.fp, wasInSession: true, reason: "connection lost")
        #expect(model.directoryDial?.current == Self.lan)
        // The Mac's user is deciding whether to allow this device: same address.
        model.dialFailed(code: "ABCD-EFGH", presentedKey: nil, wasInSession: true, reason: "")
        #expect(model.directoryDial?.current == Self.lan)
        model.cancel()
    }

    @Test("The address that last worked is dialed first")
    func lastWorkingAddressFirst() {
        let name = "lastWorkingAddressFirst"
        let model = Fixtures.model(name)
        UserDefaults(suiteName: "darko.tests.\(name)")?.set([Self.fp: Self.tailscale.pinKey],
                                                            forKey: "darko.ios.workingAddress")
        model.setLocked(false)
        var hosts: [String] = []
        model.dialHook = { host, _ in
            hosts.append(host)
            return true
        }
        model.connect(to: HostRecordV1(fp: Self.fp, name: "Studio", addrs: [Self.lan, Self.tailscale], editedAt: Date()))
        #expect(hosts == [Self.tailscale.host])
        model.cancel()
    }

    @Test("Typing another address leaves the saved Mac's dial")
    func typedAddressLeavesTheSavedMac() {
        let model = Fixtures.model()
        model.setLocked(false)
        model.dialHook = { _, _ in true }
        model.connect(to: HostRecordV1(fp: Self.fp, name: "Studio", addrs: [Self.lan, Self.tailscale], editedAt: Date()))
        #expect(model.directoryDial != nil)
        model.cancel()
        model.host = "192.0.2.40"
        model.hostKey = ""
        model.connect()
        #expect(model.directoryDial == nil)
        model.cancel()
    }

    @Test("A saved Mac's settings changed during its session hold for the redial")
    func settingsChangedInASessionHoldForTheRedial() throws {
        let model = Fixtures.model()
        model.setLocked(false)
        let directory = model.directory
        directory.recordConnection(fingerprint: Self.fp, name: "Studio", address: Self.lan, prefs: .empty)
        model.connect(to: try #require(directory.hosts.first))
        #expect(model.controller != nil)
        #expect(model.savedRecord?.curtainOnConnect == nil)

        directory.setCurtainOnConnect(for: Self.fp, true)
        directory.setRelay(for: Self.fp, enabled: false, url: nil)
        model.controller?.onConnectionFailed?()
        #expect(model.savedRecord?.curtainOnConnect == true)
        #expect(model.savedRecord?.relay == RelayConfig(enabled: false))
        model.cancel()
    }

    #if DEBUG // `applyFake(configuredWithHostKey:)`, `darkoProbe`
    @Test("A Mac trusted on first use has its Mac Settings button in that first session")
    func macSettingsInAFirstUseSession() async {
        let model = Fixtures.model()
        model.setLocked(false)
        model.host = Self.lan.host
        model.connect()
        #expect(model.dialPin == "")
        model.applyFake(configuredWithHostKey: Self.fp)
        let info = Rendered(ConnectionInfo(model: model), size: CGSize(width: 400, height: 600))
        defer { info.close() }
        await info.settle()
        #expect(info.probe("darko.macSettings") != nil)
        model.cancel()
    }
    #endif

    @Test("A saved Mac with no address (paired over Direct Wireless) that isn't nearby says so")
    func noAddressSaysItIsNotNearby() {
        let model = Fixtures.model()
        model.setLocked(false)
        model.connect(to: HostRecordV1(fp: Self.fp, name: "Studio", addrs: [], editedAt: Date()))
        #expect(model.linkOnlyDial)
        #expect(model.dialPin == Self.fp, "never trusted on first use")
        #expect(model.notice?.title == "“Studio” isn’t nearby")
        #expect(model.phase == .idle)
        #expect(model.recents.isEmpty)
    }

    // MARK: The deck's pointer

    @Test("Trackpad tap, a tap on the picture, the host's echo, a trackpad tap: the last click is at the picture tap")
    func trackpadCarriesOnFromAPictureTap() {
        let (model, presentation) = Fixtures.session(layout: .phonePortrait)
        let sink = RecordingSink()
        model.inputGate.open(to: sink)
        defer { model.inputGate.close() }
        let pad = presentation.trackpad
        let touch = presentation.touch
        pad.setCanvas(width: 1600, height: 1000)
        touch.setCanvas(width: 1600, height: 1000)
        // As the canvas wires it (`CanvasView.onPointerPlaced`).
        touch.onPointer = { [weak presentation] x, y in presentation?.picturePointerPlaced(x: x, y: y) }

        pad.hostPointer(x: 100, y: 100)
        pad.tap(button: 0, at: CGPoint(x: 10, y: 10), time: 1)
        touch.click(at: (1200, 700), button: 0, time: 2)
        pad.hostPointer(x: 1200, y: 700) // the host's echo (ignored: the pad has been used)
        pad.tap(button: 0, at: CGPoint(x: 200, y: 200), time: 3)

        #expect(sink.buttonDowns.map(\.x) == [100, 1200, 1200], "\(sink.events)")
        #expect(sink.buttonDowns.map(\.y) == [100, 700, 700], "\(sink.events)")
    }

    @Test("A picture tap doesn't move the pad's pointer while the pad holds a button")
    func padButtonKeepsItsPointer() {
        let (_, presentation) = Fixtures.session(layout: .phonePortrait)
        let pad = presentation.trackpad
        pad.setCanvas(width: 1600, height: 1000)
        pad.hostPointer(x: 300, y: 300)
        pad.pressButton(0, time: 1)
        presentation.picturePointerPlaced(x: 1200, y: 700)
        #expect(pad.pixel.0 == 300 && pad.pixel.1 == 300)
        pad.releaseButton(0)
        presentation.picturePointerPlaced(x: 1200, y: 700)
        #expect(pad.pixel.0 == 1200 && pad.pixel.1 == 700)
    }
}

struct InputEvent: Equatable {
    var kind: UInt8, x: Int, y: Int, a: Int, b: Int
}

/// Records what reaches the Mac.
final class RecordingSink: InputSink {
    private(set) var events: [InputEvent] = []

    func sendInputIfAccepted(kind: UInt8, x: Int, y: Int, a: Int, b: Int) -> Bool {
        events.append(InputEvent(kind: kind, x: x, y: y, a: a, b: b))
        return true
    }

    var buttonDowns: [InputEvent] { events.filter { $0.kind == InputKind.buttonDown } }
}
