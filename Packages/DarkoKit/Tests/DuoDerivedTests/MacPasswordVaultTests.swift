import DarkoCore
import DuoDerived
import Foundation
import LocalAuthentication
import Security
import Testing

/// The Keychain item's rules, checked on the dictionaries the vault hands to Security (no live Keychain: the
/// data-protection Keychain needs an entitled, signed app).
@Suite("Mac password Keychain item")
struct MacPasswordVaultTests {
    let password = Data(word.utf8)

    /// Records what the access control was asked to be, and hands back a real one made from it.
    final class Recorder: @unchecked Sendable {
        var asked: [(protection: CFString, flags: SecAccessControlCreateFlags)] = []
        var made: SecAccessControl?
        func make(_ protection: CFString, _ flags: SecAccessControlCreateFlags) -> SecAccessControl? {
            asked.append((protection, flags))
            made = SecAccessControlCreateWithFlags(nil, protection, flags, nil)
            return made
        }
    }

    @Test func addAttributes() throws {
        let recorder = Recorder()
        let q = try #require(MacPasswordItem.addAttributes(password, fingerprint: " " + hostFP.uppercased() + "\n",
                                                           makeAccessControl: recorder.make))
        #expect(q[kSecClass as String] as? String == kSecClassGenericPassword as String)
        #expect(q[kSecAttrService as String] as? String == "app.darko-display.mac-password")
        #expect(q[kSecAttrAccount as String] as? String == hostFP, "one item per Host, by canonical fingerprint")
        #expect(q[kSecAttrAccount as String] as? String == HostFingerprint.canonical(hostFP.uppercased()))
        #expect(q[kSecAttrSynchronizable as String] as? Bool == false, "never synchronized")
        #expect(q[kSecValueData as String] as? Data == password)
        #expect(q[kSecAttrLabel as String] as? String == "Darko Mac password")
        #expect(q[kSecAttrAccessible as String] == nil, "the protection lives only in the access control")
        // The access control: this device only, behind user presence.
        #expect(recorder.asked.count == 1)
        let asked = try #require(recorder.asked.first)
        #expect(asked.flags == .userPresence)
        #expect(asked.protection == MacPasswordItem.accessibility)
        let access = try #require(q[kSecAttrAccessControl as String])
        #expect(CFGetTypeID(access as CFTypeRef) == SecAccessControlGetTypeID())
        #expect((access as AnyObject) === recorder.made)
        #if os(macOS)
        #expect(q[kSecUseDataProtectionKeychain as String] as? Bool == true)
        #else
        #expect(q[kSecUseDataProtectionKeychain as String] == nil)
        #endif
    }

    @Test func thisDeviceOnlyProtection() {
        let protection = MacPasswordItem.accessibility as String
        #if targetEnvironment(simulator)
        #expect(protection == kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String) // no passcode in the Simulator
        #else
        #expect(protection == kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly as String)
        #endif
        let thisDeviceOnly = [kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                              kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly].map { $0 as String }
        #expect(thisDeviceOnly.contains(protection), "never a class that reaches a backup or iCloud")
        #expect(MacPasswordItem.accessControlFlags == .userPresence)
        // The system factory makes a real access control from these.
        let made = MacPasswordItem.systemAccessControl(MacPasswordItem.accessibility, .userPresence)
        #expect(made.map { CFGetTypeID($0) } == SecAccessControlGetTypeID())
    }

    @Test func noAccessControlNoItem() {
        #expect(MacPasswordItem.addAttributes(password, fingerprint: hostFP, makeAccessControl: { _, _ in nil }) == nil)
    }

    @Test func readFailsClosedWithoutUI() throws {
        let context = LAContext()
        #expect(!context.interactionNotAllowed)
        let q = MacPasswordItem.readQuery(fingerprint: hostFP.uppercased(), context: context)
        #expect(context.interactionNotAllowed, "a context that is no longer good fails instead of asking again")
        #expect((q[kSecUseAuthenticationContext as String] as AnyObject) === context, "the app lock's own context")
        #expect(q[kSecReturnData as String] as? Bool == true)
        #expect(q[kSecMatchLimit as String] as? String == kSecMatchLimitOne as String)
        #expect(q[kSecAttrAccount as String] as? String == hostFP)
        #expect(q[kSecAttrSynchronizable as String] as? Bool == false)
        #expect(q[kSecValueData as String] == nil && q[kSecAttrAccessControl as String] == nil)
    }

    @Test func findingAnItemReadsNoSecret() {
        let context = LAContext()
        let q = MacPasswordItem.existsQuery(fingerprint: hostFP, context: context)
        #expect(context.interactionNotAllowed)
        #expect(q[kSecReturnData as String] == nil)
        #expect(q[kSecMatchLimit as String] as? String == kSecMatchLimitOne as String)
        #expect(q[kSecAttrAccount as String] as? String == hostFP)
    }

    @Test func deleteAllNamesTheServiceOnly() {
        let q = MacPasswordItem.serviceQuery()
        #expect(q[kSecAttrService as String] as? String == MacPasswordItem.service)
        #expect(q[kSecAttrAccount as String] == nil, "every Host's item")
        #expect(q[kSecAttrSynchronizable as String] as? Bool == false)
        #expect(q[kSecClass as String] as? String == kSecClassGenericPassword as String)
        let one = MacPasswordItem.baseQuery(fingerprint: otherFP)
        #expect(one[kSecAttrAccount as String] as? String == otherFP)
    }

    @Test @MainActor func fakeVaultContract() {
        // The double the controller tests use behaves as the protocol says (canonical keys, deleteAll).
        let v = FakeVault()
        #expect(v.save(password, fingerprint: hostFP.uppercased()))
        #expect(v.has(fingerprint: hostFP) && !v.has(fingerprint: otherFP))
        #expect(v.read(fingerprint: " " + hostFP, context: LAContext()) == password)
        v.deleteAll()
        #expect(!v.has(fingerprint: hostFP))
    }
}
