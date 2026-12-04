// Adapted from Duo Desktop app/DuoDesktop/AutoUnlock.swift (`MacPasswordKeeping`, `MacPasswordKeychain`) at 8249be0.
// MIT, Copyright (c) 2026 Ben Thompson.
// darko-display changes (extras blueprint §2.2): items keyed by the Host's canonical key fingerprint instead of a Mac
// id; the darko service name; `deleteAll()` for App Lock off; `kSecUseDataProtectionKeychain` on macOS (the Mac
// Viewer); `@MainActor` for Swift 6; the query and attribute dictionaries built by a pure `MacPasswordItem` with an
// injected access-control factory, so tests check every security attribute without a live Keychain.
import DarkoCore
import Foundation
import LocalAuthentication
import Security

/// Where the Macs' passwords are kept (the real Keychain, or a test double). Never in `HostRecordV1`, CloudKit,
/// UserDefaults or a log.
@MainActor
public protocol MacPasswordKeeping: AnyObject {
    /// Replaces this Host's item. False when the Keychain refused it.
    func save(_ password: Data, fingerprint: String) -> Bool
    func delete(fingerprint: String)
    /// Read with the app lock's evaluated context, showing nothing: nil when the context is gone or no longer good
    /// (fails closed, never asks again), or the read fails.
    func read(fingerprint: String, context: LAContext) -> Data?
    /// Whether this Host has an item at all (asks nothing, reads no secret). A missing item (a restored or moved
    /// device: the item is this-device-only, the directory is not) is told apart from a failed read.
    func has(fingerprint: String) -> Bool
    /// Every saved Mac password goes (App Lock turned off).
    func deleteAll()
}

/// The Keychain item's shape, pure. One generic password per Host: service `app.darko-display.mac-password`, account
/// the canonical fingerprint, never synchronized, this device only, behind user presence.
public enum MacPasswordItem {
    public static let service = "app.darko-display.mac-password"
    public static let label = "Darko Mac password"
    /// The access control's flags: the device owner must be present (biometrics or passcode) to read the data.
    public static let accessControlFlags: SecAccessControlCreateFlags = .userPresence

    /// The item's protection: this device only, never in a backup or iCloud. A device needs a passcode set
    /// (`WhenPasscodeSet`, strictly stronger: the item is destroyed if the passcode is removed); the Simulator has no
    /// passcode, so there it is `WhenUnlocked` (still this device only, still behind user presence).
    public static var accessibility: CFString {
        #if targetEnvironment(simulator)
        kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        #else
        kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly
        #endif
    }

    /// Makes the item's access control (tests pass a recorder to see the protection and flags asked for).
    public typealias AccessControlFactory = (CFString, SecAccessControlCreateFlags) -> SecAccessControl?

    public static func systemAccessControl(_ protection: CFString,
                                           _ flags: SecAccessControlCreateFlags) -> SecAccessControl? {
        SecAccessControlCreateWithFlags(nil, protection, flags, nil)
    }

    /// Every item of the service, never synchronized (and in the data-protection Keychain on macOS, which is what
    /// makes the accessibility and access-control rules apply there).
    public static func serviceQuery() -> [String: Any] {
        var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrSynchronizable as String: kCFBooleanFalse as Any]
        #if os(macOS)
        q[kSecUseDataProtectionKeychain as String] = true
        #endif
        return q
    }

    /// The query naming one Host's item.
    public static func baseQuery(fingerprint: String) -> [String: Any] {
        var q = serviceQuery()
        q[kSecAttrAccount as String] = HostFingerprint.canonical(fingerprint)
        return q
    }

    /// The attributes a new item is added with. The protection lives only in the access control (an item may not
    /// carry both `kSecAttrAccessible` and `kSecAttrAccessControl`). Nil when the access control can't be made.
    public static func addAttributes(_ password: Data, fingerprint: String,
                                     makeAccessControl: AccessControlFactory = systemAccessControl) -> [String: Any]? {
        guard let access = makeAccessControl(accessibility, accessControlFlags) else { return nil }
        var q = baseQuery(fingerprint: fingerprint)
        q[kSecAttrAccessControl as String] = access
        q[kSecValueData as String] = password
        q[kSecAttrLabel as String] = label
        return q
    }

    /// The read: the data, one item, with `context`, which is set to never show UI, so a context that is no longer
    /// good fails instead of asking again.
    public static func readQuery(fingerprint: String, context: LAContext) -> [String: Any] {
        context.interactionNotAllowed = true
        var q = baseQuery(fingerprint: fingerprint)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        q[kSecUseAuthenticationContext as String] = context
        return q
    }

    /// Finding the item: attributes only, no data, no UI (the item's protection does not apply to finding it).
    public static func existsQuery(fingerprint: String, context: LAContext) -> [String: Any] {
        context.interactionNotAllowed = true
        var q = baseQuery(fingerprint: fingerprint)
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        q[kSecUseAuthenticationContext as String] = context
        return q
    }
}

/// The real Keychain.
@MainActor
public final class MacPasswordVault: MacPasswordKeeping {
    public static let shared = MacPasswordVault()

    /// The last save's Keychain status (an error code only, for the log).
    public private(set) var lastSaveStatus: OSStatus = errSecSuccess

    public init() {}

    public func save(_ password: Data, fingerprint: String) -> Bool {
        delete(fingerprint: fingerprint)
        guard let q = MacPasswordItem.addAttributes(password, fingerprint: fingerprint) else {
            lastSaveStatus = errSecParam
            return false
        }
        lastSaveStatus = SecItemAdd(q as CFDictionary, nil)
        return lastSaveStatus == errSecSuccess
    }

    public func delete(fingerprint: String) {
        SecItemDelete(MacPasswordItem.baseQuery(fingerprint: fingerprint) as CFDictionary)
    }

    public func read(fingerprint: String, context: LAContext) -> Data? {
        var out: CFTypeRef?
        let q = MacPasswordItem.readQuery(fingerprint: fingerprint, context: context)
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess else { return nil }
        return out as? Data
    }

    public func has(fingerprint: String) -> Bool {
        let q = MacPasswordItem.existsQuery(fingerprint: fingerprint, context: LAContext())
        return SecItemCopyMatching(q as CFDictionary, nil) != errSecItemNotFound
    }

    public func deleteAll() {
        SecItemDelete(MacPasswordItem.serviceQuery() as CFDictionary)
    }
}
