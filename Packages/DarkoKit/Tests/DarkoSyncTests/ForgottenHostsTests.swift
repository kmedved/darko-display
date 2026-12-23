// darko-display (MIT). Forget Saved Key after a saved Mac's key rotated (`ForgottenHosts`): the live loop was a Mac
// saved at two addresses whose key changed. Forget Saved Key forgot one pin, Your Macs kept the old key, and every
// Connect seeded it back.
import DarkoCore
import DarkoSync
import Foundation
import Testing

@Suite("Forget Saved Key after a key rotation") @MainActor
struct ForgottenHostsTests {
    static let oldFP = "4b6a5d0e1c2f3a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3"
    static let newFP = "9e8d7c6b5a49382716051f2e3d4c5b6a798897a6b5c4d3e2f1a0b9c8d7e6f5a4"
    static let otherFP = "c0ffee00c0ffee00c0ffee00c0ffee00c0ffee00c0ffee00c0ffee00c0ffee00"
    static let lan = HostAddress(kind: .lan, host: "m5promax.local")
    static let tailnet = HostAddress(kind: .magicDNS, host: "konstantins-macbook-pro-1.taild8f5ba.ts.net")
    static let miniLAN = HostAddress(kind: .lan, host: "konstantins-mac-mini.local")
    static let prefs = HostPrefs(source: "window", view: "follow", fidelity: 2, aa: 0.75, audio: false)
    static let relay = RelayConfig(url: "https://relay.example.net", enabled: false)

    let folder = FileManager.default.temporaryDirectory
        .appending(path: "darko-forgotten-tests-\(UUID().uuidString)", directoryHint: .isDirectory)

    func directory() throws -> LocalHostDirectory {
        try LocalHostDirectory(store: HostDirectoryStore(
            url: folder.appending(path: HostDirectoryStore.fileName, directoryHint: .notDirectory)))
    }

    static func macBookPro(_ fp: String = oldFP) -> HostRecordV1 {
        HostRecordV1(fp: fp, name: "MacBook Pro (M5)", addrs: [lan, tailnet], prefs: prefs, editedAt: t0,
                     relay: relay, curtainOnConnect: true)
    }

    static func macMini(addrs: [HostAddress] = [miniLAN]) -> HostRecordV1 {
        HostRecordV1(fp: fpB, name: "Mac mini", addrs: addrs, editedAt: t0)
    }

    @Test("A two-address Mac whose key rotated: forgotten everywhere, then saved again under its new key, intact")
    func rotationRestoresTheMacUnderItsNewKey() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let backend = try directory()
        try backend.save(Self.macBookPro())
        try backend.save(Self.macMini())
        var forgotten = ForgottenHosts()

        // Forget Saved Key, from the alert for m5promax.local (the key spelled as a Viewer may hand it over).
        let result = try forgotten.forgetKey(" " + Self.oldFP.uppercased(), host: "m5promax.local", port: 4433,
                                             in: backend, at: t0 + 60)
        #expect(result.fingerprint == Self.oldFP)
        #expect(result.removed == [Self.macBookPro()])
        #expect(result.addresses.map(\.pinKey) == [Self.lan.pinKey, Self.tailnet.pinKey])
        // The stale row is gone from Your Macs, as a tombstone (so every other device removes it too).
        #expect(backend.hosts.map(\.name) == ["Mac mini"])
        #expect(backend.record(fingerprint: Self.oldFP) == nil)
        #expect(backend.snapshot.record(fingerprint: Self.oldFP)?.removed == true)

        // The pins forgotten: every address of the Mac still holding the old key, in whatever case it was written.
        let pins = [Self.lan.pinKey: Self.oldFP, Self.tailnet.pinKey: Self.oldFP.uppercased(),
                    Self.miniLAN.pinKey: fpB]
        #expect(result.pinsToForget { pins[$0.pinKey] }.map(\.pinKey) == [Self.lan.pinKey, Self.tailnet.pinKey])

        // The next Connect, trusted on first use, proves the new key at m5promax.local.
        let restored = try #require(try forgotten.restore(at: Self.lan, fingerprint: Self.newFP, in: backend,
                                                          at: t0 + 120))
        #expect(restored.fp == Self.newFP)
        #expect(restored.name == "MacBook Pro (M5)")
        #expect(restored.addrs == [Self.lan, Self.tailnet], "both addresses: m5promax.local +1")
        #expect(restored.prefs == Self.prefs)
        #expect(restored.relay == Self.relay)
        #expect(restored.curtainOnConnect == true)
        #expect(backend.record(fingerprint: Self.newFP) == restored)
        #expect(backend.hosts.map(\.name) == ["Mac mini", "MacBook Pro (M5)"])
        // Restored once: nothing waits at either address any more.
        #expect(try forgotten.restore(at: Self.tailnet, fingerprint: Self.otherFP, in: backend) == nil)
    }

    @Test("The new key proved at the Mac's other address brings it back the same way")
    func siblingAddressRestoresToo() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let backend = try directory()
        try backend.save(Self.macBookPro())
        var forgotten = ForgottenHosts()
        try forgotten.forgetKey(Self.oldFP, host: Self.lan.host, port: 4433, in: backend, at: t0 + 60)
        let restored = try #require(try forgotten.restore(at: Self.tailnet, fingerprint: Self.newFP, in: backend,
                                                          at: t0 + 120))
        #expect(restored.addrs == [Self.lan, Self.tailnet])
        #expect(restored.name == "MacBook Pro (M5)")
    }

    @Test("The address that presented the new key, if it wasn't saved, goes first; the saved ones follow")
    func unsavedMismatchedAddressLeads() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let backend = try directory()
        try backend.save(Self.macBookPro())
        var forgotten = ForgottenHosts()
        let ip = HostAddress(kind: .lan, host: "192.168.1.50")
        let result = try forgotten.forgetKey(Self.oldFP, host: ip.host, port: 4433, in: backend, at: t0 + 60)
        #expect(result.addresses.map(\.pinKey) == [ip.pinKey, Self.lan.pinKey, Self.tailnet.pinKey])
        let restored = try #require(try forgotten.restore(at: ip, fingerprint: Self.newFP, in: backend, at: t0 + 120))
        #expect(restored.addrs == [ip, Self.lan, Self.tailnet])
    }

    @Test("A Mac already saved under the new key keeps its own name, addresses and settings")
    func existingMacUnderTheNewKeyIsNotOverwritten() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let backend = try directory()
        try backend.save(Self.macBookPro())
        var forgotten = ForgottenHosts()
        try forgotten.forgetKey(Self.oldFP, host: Self.lan.host, port: 4433, in: backend, at: t0 + 60)
        // Another device saved the Mac again under its new key meanwhile (or the key is another Mac's).
        let basement = HostRecordV1(fp: Self.newFP, name: "Basement", addrs: [HostAddress(kind: .lan, host: "b.local")],
                                    editedAt: t0 + 90)
        try backend.save(basement)
        #expect(try forgotten.restore(at: Self.lan, fingerprint: Self.newFP, in: backend, at: t0 + 120) == nil)
        #expect(backend.record(fingerprint: Self.newFP) == basement)
        #expect(try forgotten.restore(at: Self.tailnet, fingerprint: Self.otherFP, in: backend) == nil,
                "it stops waiting: the Mac is saved")
    }

    @Test("Another saved Mac at the address the new key was proved at: nothing restored there, still waiting")
    func addressHeldByAnotherMacIsNotTaken() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let backend = try directory()
        try backend.save(Self.macBookPro())
        var forgotten = ForgottenHosts()
        try forgotten.forgetKey(Self.oldFP, host: Self.lan.host, port: 4433, in: backend, at: t0 + 60)
        try backend.save(Self.macMini(addrs: [Self.lan]))
        #expect(try forgotten.restore(at: Self.lan, fingerprint: Self.newFP, in: backend, at: t0 + 120) == nil)
        #expect(backend.record(fingerprint: Self.newFP) == nil)
        #expect(backend.record(fingerprint: fpB)?.addrs == [Self.lan])
        #expect(try forgotten.restore(at: Self.tailnet, fingerprint: Self.newFP, in: backend)?.name
                == "MacBook Pro (M5)", "still waiting at its other address")
    }

    @Test("A sibling address another saved Mac holds isn't taken from it")
    func siblingHeldByAnotherMacIsSkipped() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let backend = try directory()
        try backend.save(Self.macBookPro())
        var forgotten = ForgottenHosts()
        try forgotten.forgetKey(Self.oldFP, host: Self.lan.host, port: 4433, in: backend, at: t0 + 60)
        try backend.save(Self.macMini(addrs: [Self.miniLAN, Self.tailnet]))
        let restored = try #require(try forgotten.restore(at: Self.lan, fingerprint: Self.newFP, in: backend,
                                                          at: t0 + 120))
        #expect(restored.addrs == [Self.lan])
        #expect(backend.record(fingerprint: fpB)?.addrs == [Self.miniLAN, Self.tailnet])
    }

    @Test("Forgetting a key no saved Mac has removes nothing and waits for nothing")
    func forgettingAnotherKeyLeavesTheDirectoryAlone() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let backend = try directory()
        try backend.save(Self.macBookPro())
        try backend.save(Self.macMini())
        var forgotten = ForgottenHosts()
        let result = try forgotten.forgetKey(Self.otherFP, host: Self.lan.host, port: 4433, in: backend, at: t0 + 60)
        #expect(result.removed.isEmpty)
        #expect(result.addresses == [Self.lan])
        #expect(backend.hosts == [Self.macMini(), Self.macBookPro()])
        // Only a pin holding exactly the forgotten key would be forgotten.
        #expect(result.pinsToForget { _ in Self.oldFP }.isEmpty)
        #expect(result.pinsToForget { _ in Self.otherFP } == [Self.lan])
        #expect(try forgotten.restore(at: Self.lan, fingerprint: Self.newFP, in: backend) == nil)
    }

    @Test("A connect that mustn't undo a removal restores nothing over the key's tombstone")
    func noRestoreOverATombstoneWhenNotRestoring() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let backend = try directory()
        try backend.save(Self.macBookPro())
        try backend.save(Self.macMini())
        try backend.remove(fingerprint: fpB, at: t0 + 30)
        var forgotten = ForgottenHosts()
        try forgotten.forgetKey(Self.oldFP, host: Self.lan.host, port: 4433, in: backend, at: t0 + 60)
        // The proven key is one whose Mac was removed on purpose: an automatic reconnect brings nothing back.
        #expect(try forgotten.restore(at: Self.lan, fingerprint: fpB, in: backend, restoringRemoved: false,
                                      at: t0 + 120) == nil)
        #expect(backend.record(fingerprint: fpB) == nil)
    }
}
