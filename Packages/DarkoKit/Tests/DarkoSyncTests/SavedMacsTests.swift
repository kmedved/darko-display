import DarkoCore
import DarkoSync
import Foundation
import Testing

@Suite("Saved Macs") @MainActor
struct SavedMacsTests {
    /// An app's own part: whether edits are allowed, and which keys it was told to let go of.
    final class Model: SavedMacs {
        var editable = true
        var retired: [String] = []
        override func mayEdit() -> Bool { editable }
        override func keyRetired(_ fingerprint: String) { retired.append(fingerprint) }
    }

    static let lan = HostAddress(kind: .lan, host: "studio.local")
    static let tailnet = HostAddress(kind: .magicDNS, host: "studio.tailnet.ts.net")

    let folder = FileManager.default.temporaryDirectory
        .appending(path: "darko-saved-macs-\(UUID().uuidString)", directoryHint: .isDirectory)

    func model(_ newAddress: SavedMacs.NewAddress) throws -> Model {
        Model(backend: try LocalHostDirectory(store: HostDirectoryStore(
            url: folder.appending(path: HostDirectoryStore.fileName, directoryHint: .notDirectory))),
              newAddress: newAddress)
    }

    @Test("A proved key saves the Mac; each app puts a new address where it always has")
    func provedKeySavesTheMac() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let mac = try model(.last)
        #expect(mac.recordVerified(fingerprint: fpA.uppercased(), name: "Studio", address: Self.lan,
                                   restoringRemoved: false).conflicts.isEmpty)
        mac.setRelay(for: fpA, enabled: false, url: nil)
        mac.setCurtainOnConnect(for: fpA, true)
        _ = mac.recordVerified(fingerprint: fpA, name: "Another name", address: Self.tailnet, restoringRemoved: false)
        let saved = try #require(mac.record(fingerprint: fpA))
        #expect(saved.name == "Studio" && saved.addrs == [Self.lan, Self.tailnet])
        #expect(saved.relay == RelayConfig(enabled: false) && saved.curtainOnConnect == true, "its settings stay")
        // The same address spelled another way: the Mac Viewer leaves it, iOS takes it as the session reached it.
        let shouted = HostAddress(kind: .lan, host: "Studio.Tailnet.TS.net")
        _ = mac.recordVerified(fingerprint: fpA, name: "", address: shouted, restoringRemoved: false)
        #expect(mac.hosts == [saved])

        let phone = try model(.first)
        _ = phone.recordVerified(fingerprint: fpA, name: "", address: shouted, prefs: HostPrefs(aa: 0.75),
                                 restoringRemoved: true)
        #expect(phone.hosts.first?.addrs == [shouted, Self.lan] && phone.hosts.first?.prefs.aa == 0.75)
    }

    @Test("An address saved under another key is a conflict: nothing is saved until the person confirms it")
    func anotherKeyIsAConflict() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let macs = try model(.last)
        _ = macs.recordVerified(fingerprint: fpA, name: "Studio", address: Self.lan, restoringRemoved: false)
        _ = macs.recordVerified(fingerprint: fpA, name: "Studio", address: Self.tailnet, restoringRemoved: false)
        let before = macs.hosts
        #expect(macs.recordVerified(fingerprint: fpB, name: "x", address: Self.lan, restoringRemoved: false)
            .conflicts == before)
        #expect(macs.hosts == before)

        macs.moveAddress(Self.lan, toKey: fpB, name: "Studio")
        #expect(macs.record(fingerprint: fpB)?.addrs == [Self.lan])
        #expect(macs.record(fingerprint: fpA)?.addrs == [Self.tailnet])
        #expect(macs.retired.isEmpty)
        macs.moveAddress(Self.tailnet, toKey: fpB, name: "Studio")
        #expect(macs.hosts.map(\.fp) == [fpB], "a Mac left with no address is removed")
        #expect(macs.hosts.first?.addrs == [Self.lan, Self.tailnet] && macs.retired == [fpA])
    }

    @Test("A connect never brings back a removed Mac, and a forgotten key's Mac comes back under its new one")
    func removedAndForgotten() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let macs = try model(.last)
        _ = macs.recordVerified(fingerprint: fpA, name: "Studio", address: Self.lan, restoringRemoved: false)
        macs.remove(try #require(macs.hosts.first))
        #expect(macs.hosts.isEmpty && macs.retired == [fpA])
        _ = macs.recordVerified(fingerprint: fpA, name: "Studio", address: Self.lan, restoringRemoved: false)
        #expect(macs.hosts.isEmpty)
        _ = macs.recordVerified(fingerprint: fpA, name: "Studio", address: Self.lan, restoringRemoved: true)
        #expect(macs.hosts.map(\.name) == ["Studio"])

        #expect(macs.forgetKey(fpA, host: Self.lan.host, port: Self.lan.port)?.removed.count == 1)
        #expect(macs.hosts.isEmpty && macs.retired == [fpA, fpA])
        let verified = macs.recordVerified(fingerprint: fpB, name: "x", address: Self.lan, restoringRemoved: false)
        #expect(verified.restored?.name == "Studio" && macs.hosts.map(\.fp) == [fpB])
    }

    @Test("An edit changes the Mac as it is now, and nothing while the app may not write")
    func editsWorkOnTheCurrentRecord() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let macs = try model(.first)
        _ = macs.recordVerified(fingerprint: fpA, name: "Studio", address: Self.lan, restoringRemoved: true)
        let opened = try #require(macs.hosts.first)
        _ = macs.recordVerified(fingerprint: fpA, name: "", address: Self.tailnet, restoringRemoved: true)
        macs.rename(opened, to: "  Attic ")
        #expect(macs.hosts.first?.name == "Attic")
        #expect(macs.hosts.first?.addrs == [Self.tailnet, Self.lan], "what synced in under the open menu stays")

        macs.editable = false
        let before = macs.hosts
        macs.rename(opened, to: "Cellar")
        macs.setCurtainOnConnect(for: fpA, true)
        macs.remove(opened)
        macs.moveAddress(Self.lan, toKey: fpB, name: "Studio")
        #expect(macs.forgetKey(fpA, host: Self.lan.host, port: Self.lan.port) == nil)
        #expect(macs.hosts == before && macs.retired.isEmpty)

        macs.editable = true
        macs.remove(opened)
        macs.rename(opened, to: "Cellar")
        #expect(macs.hosts.isEmpty, "renaming a Mac removed meanwhile doesn't bring it back")
    }

    @Test("The address that worked is kept by key, in either spelling of it")
    func workingAddresses() throws {
        let suite = "darko.tests.workingAddresses.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let working = WorkingAddresses(key: "darko.ios.workingAddress", defaults: defaults)
        #expect(working[fpA] == nil)
        working.remember(Self.lan, fingerprint: fpA.uppercased())
        working.remember(Self.tailnet, fingerprint: fpB)
        #expect(working[fpA] == Self.lan.pinKey)
        #expect(defaults.dictionary(forKey: "darko.ios.workingAddress") as? [String: String]
            == [fpA: Self.lan.pinKey, fpB: Self.tailnet.pinKey])
        working.forget(fpA)
        #expect(defaults.dictionary(forKey: "darko.ios.workingAddress") as? [String: String]
            == [fpB: Self.tailnet.pinKey])
    }
}
