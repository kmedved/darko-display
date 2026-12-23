// darko-display (MIT). A saved Mac whose key rotated: Forget Saved Key forgets the old one everywhere it was kept, so
// the next Connect from My Hosts can't seed it back and meet the same "new identity" alert, forever.
@testable import DarkoDisplay
import DarkoRelay
import DarkoSync
import DuoDerived
import Foundation
import GlassActTransport
import Testing

@MainActor
@Suite("Forget Saved Key after a saved Mac's key rotated", .serialized)
struct HostKeyRotationTests {
    static let oldFP = "4b6a5d0e1c2f3a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3"
    static let newFP = "9e8d7c6b5a49382716051f2e3d4c5b6a798897a6b5c4d3e2f1a0b9c8d7e6f5a4"
    static let miniFP = String(repeating: "5a", count: 32)
    static let lan = HostAddress(kind: .lan, host: "m5promax.local")
    static let tailnet = HostAddress(kind: .magicDNS, host: "konstantins-macbook-pro-1.taild8f5ba.ts.net")
    static let miniLAN = HostAddress(kind: .lan, host: "konstantins-mac-mini.local")

    @Test("Forget Saved Key forgets every address, leaves My Hosts, dials the new key on first use, then saves it back")
    func forgetSavedKeyEndsTheLoop() throws {
        let rig = Fixtures.rig()
        let model = rig.model, knownHosts = rig.knownHosts, directory = model.directory
        model.setLocked(false)

        // My Hosts: the MacBook Pro at two addresses, both pinned to its old key from earlier connections, with
        // its relay and curtain choices and a saved Mac password; and an unrelated Mac mini.
        let prefs = HostPrefs(source: "display", view: "fit", fidelity: 0, aa: 1.0, audio: true)
        directory.recordConnection(fingerprint: Self.oldFP, name: "MacBook Pro (M5)", address: Self.tailnet, prefs: prefs)
        directory.recordConnection(fingerprint: Self.oldFP, name: "MacBook Pro (M5)", address: Self.lan, prefs: prefs)
        directory.setRelay(for: Self.oldFP, enabled: false, url: nil)
        directory.setCurtainOnConnect(for: Self.oldFP, true)
        directory.recordConnection(fingerprint: Self.miniFP, name: "Mac mini", address: Self.miniLAN, prefs: prefs)
        try knownHosts.remember(host: Self.lan.host, port: Self.lan.port, fingerprint: Self.oldFP)
        try knownHosts.remember(host: Self.tailnet.host, port: Self.tailnet.port, fingerprint: Self.oldFP)
        try knownHosts.remember(host: Self.miniLAN.host, port: Self.miniLAN.port, fingerprint: Self.miniFP)
        #expect(rig.vault.save(Data("hunter2".utf8), fingerprint: Self.oldFP))
        AutoUnlockRules.setOn(true, fingerprint: Self.oldFP, in: rig.defaults)
        let saved = try #require(directory.hosts.first { $0.fp == Self.oldFP })
        #expect(saved.addrs == [Self.lan, Self.tailnet])

        // Connect from My Hosts: both addresses are asked for the old key, and the Mac presents its new one. That
        // address is dialed, pinned to the old key, so the person is told.
        model.connect(to: saved)
        #expect(model.controller == nil && model.dialPin == Self.oldFP)
        model.raceFinished(.unanswered(otherKey: Self.lan))
        #expect(model.controller != nil)
        #expect(model.dialPin == Self.oldFP)
        #expect(model.directoryDial != nil)
        model.controller?.onHostKeyChanged?(Self.oldFP, Self.newFP)
        #expect(model.controller == nil)
        #expect(model.phase == .idle)
        #expect(model.notice?.offersForgetKey == true, "\(String(describing: model.notice))")
        #expect(model.notice?.title == "“MacBook Pro (M5)” has a new identity")

        model.forgetSavedKey()
        // Every address of the Mac forgot the old key; the Mac mini's pin is untouched.
        #expect(knownHosts.fingerprint(host: Self.lan.host, port: Self.lan.port) == nil)
        #expect(knownHosts.fingerprint(host: Self.tailnet.host, port: Self.tailnet.port) == nil)
        #expect(knownHosts.fingerprint(host: Self.miniLAN.host, port: Self.miniLAN.port) == Self.miniFP)
        // Nothing left to pin the old key: not the connect screen, not the saved Mac's dial, not My Hosts.
        #expect(model.hostKey == "")
        #expect(model.directoryDial == nil)
        #expect(directory.hosts.map(\.name) == ["Mac mini"])
        // Its saved Mac password and Auto-Unlock went with the old key.
        #expect(!AutoUnlockRules.isOn(Self.oldFP, in: rig.defaults))
        #expect(!rig.vault.has(fingerprint: Self.oldFP))
        #expect(model.notice?.kind == .info)

        // Connect again (the same address on the connect screen): trusted on first use, no loop.
        #expect(model.host == Self.lan.host)
        model.connect()
        #expect(model.controller != nil)
        #expect(model.dialPin == "", "the next dial must not pin the forgotten key")
        #expect(model.directoryDial == nil)

        // The session proves the new key: pinned for m5promax.local, and the Mac is back in My Hosts under it,
        // with its name, both addresses and its relay and curtain choices.
        model.applyFake(configuredWithHostKey: Self.newFP)
        #expect(knownHosts.fingerprint(host: Self.lan.host, port: Self.lan.port) == Self.newFP)
        let restored = try #require(directory.hosts.first { $0.fp == Self.newFP })
        #expect(restored.name == "MacBook Pro (M5)")
        #expect(Set(restored.addrs.map(\.pinKey)) == [Self.lan.pinKey, Self.tailnet.pinKey])
        #expect(HostDirectoryModel.addressLine(restored) == "m5promax.local +1")
        #expect(restored.relay == RelayConfig(enabled: false))
        #expect(restored.curtainOnConnect == true)
        #expect(directory.hosts.contains { $0.fp == Self.oldFP } == false)
        #expect(directory.hosts.count == 2)
        model.cancel()

        // From My Hosts again: pinned to the new key at every address, no "Key changed", no alert.
        model.connect(to: restored)
        #expect(model.pinConflict == nil)
        model.raceFinished(.direct(Self.lan))
        #expect(model.controller != nil)
        #expect(model.dialPin == Self.newFP)
        #expect(knownHosts.fingerprint(host: Self.tailnet.host, port: Self.tailnet.port) == Self.newFP)
        model.cancel()
    }

    @Test("A Host key entered for the dial gets no Forget, and forgetting leaves My Hosts alone")
    func enteredKeyIsCancelOnly() throws {
        let model = Fixtures.model()
        model.setLocked(false)
        model.directory.recordConnection(fingerprint: Self.miniFP, name: "Mac mini", address: Self.miniLAN,
                                         prefs: .empty)
        model.host = Self.lan.host
        model.hostKey = Self.oldFP
        model.connect()
        #expect(model.dialPin == Self.oldFP)
        model.controller?.onHostKeyChanged?(Self.oldFP, Self.newFP)
        #expect(model.notice?.offersForgetKey == false)
        #expect(model.notice?.title == "The host key doesn’t match")
        #expect(model.hostKey == Self.oldFP, "the entered key stays for the person to clear")
        #expect(model.directory.hosts.map(\.name) == ["Mac mini"])
    }

    @Test("When no address answers the race they are dialed in turn, pinned, past one that stays silent")
    func silentRaceDialsTheNextAddress() throws {
        let model = Fixtures.model()
        model.setLocked(false)
        for address in [Self.tailnet, Self.lan] {
            model.directory.recordConnection(fingerprint: Self.oldFP, name: "MacBook Pro (M5)", address: address,
                                             prefs: .empty)
        }
        let saved = try #require(model.directory.hosts.first)
        model.connect(to: saved)
        var dialed: [String] = []
        for _ in 0 ..< 3 {
            #expect(model.controller == nil)
            model.raceFinished(.unanswered(otherKey: nil))
            #expect(model.controller != nil && model.dialPin == Self.oldFP)
            dialed.append(model.host)
            model.controller?.onConnectionFailed?()
            model.connect() // the redial, before its delay
        }
        let order = try #require(model.directoryDial).addresses.map(\.host)
        #expect(dialed == [order[0], order[1], order[0]])
        model.cancel()
    }
}
