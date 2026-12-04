// darko-display (MIT). From the M1 simulator review: a saved Mac with a LAN and a Tailscale address is reachable
// away from home (each address in turn, one pinned key), and the trackpad deck carries on from a pointer the
// picture's touch put down.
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
    static let lan = HostAddress(kind: .lan, host: "192.168.1.20")
    static let tailscale = HostAddress(kind: .tailscale, host: "100.101.102.103")
    static let magicDNS = HostAddress(kind: .magicDNS, host: "studio.tailnet.ts.net")

    // MARK: Saved addresses

    @Test("Dial order: the address that last worked, then LAN, Tailscale, MagicDNS; one per address")
    func dialOrder() {
        #expect(DirectoryDial.ordered([Self.magicDNS, Self.tailscale, Self.lan], lastWorking: nil)
            == [Self.lan, Self.tailscale, Self.magicDNS])
        #expect(DirectoryDial.ordered([Self.lan, Self.tailscale, Self.magicDNS], lastWorking: Self.tailscale.pinKey)
            == [Self.tailscale, Self.lan, Self.magicDNS])
        // The same address twice (a trailing dot, another case) is dialed once.
        let again = HostAddress(kind: .lan, host: "192.168.1.20.")
        #expect(DirectoryDial.ordered([Self.lan, again, Self.tailscale], lastWorking: nil) == [Self.lan, Self.tailscale])
    }

    @Test("A Mac saved at LAN and Tailscale: an unreachable LAN dial moves on to Tailscale, pinned to the same key")
    func unreachableLANMovesToTailscale() async throws {
        let model = Fixtures.model()
        model.setLocked(false)
        var dials: [(host: String, port: UInt16, pin: String)] = []
        model.dialHook = { [weak model] host, port in
            dials.append((host, port, model?.dialPin ?? ""))
            return true
        }
        let record = HostRecordV1(fp: Self.fp, name: "Studio", addrs: [Self.lan, Self.tailscale], editedAt: Date())
        model.connect(to: record)
        #expect(dials.count == 1)
        #expect(dials.last?.host == Self.lan.host)
        #expect(dials.last?.pin == Self.fp)
        #expect(model.sessionName == "Studio")

        // The LAN address never answered (no key seen, nothing to approve): the redial goes to Tailscale.
        model.dialFailed(code: nil, presentedKey: nil, wasInSession: false, reason: "timed out")
        #expect(model.directoryDial?.current == Self.tailscale)
        #expect(model.host == Self.tailscale.host)
        #expect(model.hostKey == Self.fp)
        try await Task.sleep(for: .seconds(1.6)) // the first pass's next address goes at once (Carbon #6)
        #expect(dials.count == 2)
        #expect(dials.last?.host == Self.tailscale.host)
        #expect(dials.last?.port == Self.tailscale.port)
        #expect(dials.last?.pin == Self.fp, "the Tailscale dial must pin the record's key, never trust on first use")

        // Tailscale didn't answer either: back to the LAN (wrapping), the key unchanged.
        model.dialFailed(code: nil, presentedKey: nil, wasInSession: false, reason: "timed out")
        #expect(model.directoryDial?.current == Self.lan)
        #expect(model.hostKey == Self.fp)
        model.cancel()
    }

    @Test("A dial that reached the Mac (its key seen, or its user deciding) stays at that address")
    func reachedAddressIsKept() {
        let model = Fixtures.model()
        model.setLocked(false)
        model.dialHook = { _, _ in true }
        model.connect(addresses: [Self.lan, Self.tailscale], fingerprint: Self.fp, name: "Studio")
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

    @Test("Typing another address leaves the saved Mac's rotation")
    func typedAddressLeavesTheRotation() {
        let model = Fixtures.model()
        model.setLocked(false)
        model.dialHook = { _, _ in true }
        model.connect(addresses: [Self.lan, Self.tailscale], fingerprint: Self.fp, name: "Studio")
        #expect(model.directoryDial != nil)
        model.cancel()
        model.host = "192.0.2.40"
        model.hostKey = ""
        model.connect()
        #expect(model.directoryDial == nil)
        model.cancel()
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

/// Records what reaches the Mac.
final class RecordingSink: InputSink {
    private(set) var events: [InputEvent] = []

    func sendInput(kind: UInt8, x: Int, y: Int, a: Int, b: Int) {
        events.append(InputEvent(kind: kind, x: x, y: y, a: a, b: b))
    }

    var buttonDowns: [InputEvent] { events.filter { $0.kind == InputKind.buttonDown } }
}
