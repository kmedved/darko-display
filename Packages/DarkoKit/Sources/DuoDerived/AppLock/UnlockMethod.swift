// Adapted from Duo Desktop app/DuoDesktop/UnlockMethod.swift at 8249be0. MIT, Copyright (c) 2026 Ben Thompson.
// darko-display changes: public API; the device-read cache is main-actor state instead of a lock-guarded
// `nonisolated(unsafe)` static; Duo's simulator switches become `forced`; sentences name Darko and the relock
// setting, and Duo's Terminal/KVM/auto-unlock sentences are dropped (not ported).
import Foundation
import LocalAuthentication

/// The device's own way of unlocking, named the way Apple writes it. Every word people read about the app lock comes
/// from here, so no screen keeps its own copy.
public enum UnlockMethod: String, CaseIterable, Sendable {
    case faceID, touchID, opticID
    /// No enrolled Face ID / Touch ID / Optic ID (or none on the device): the lock uses the device passcode.
    case passcode

    /// The app's name in the sentences.
    public static let appName = "Darko"

    /// Tests and the Simulator harness: pretend the device has this method.
    @MainActor public static var forced: UnlockMethod?

    /// What this device has now: the enrolled method; `.passcode` when nothing is enrolled or there is no such
    /// hardware. Read from the cache (`Device`), never from LocalAuthentication in a view's body.
    @MainActor public static var current: UnlockMethod { forced ?? Device.now.current }

    /// The method the device's hardware offers even when it is not set up (for "Set up … in Settings"); nil: none.
    @MainActor public static var hardware: UnlockMethod? {
        if let forced { return forced == .passcode ? nil : forced }
        return Device.now.hardware
    }

    /// The device has Face ID (or Touch ID / Optic ID) set up, but this app was refused it; the lock goes on with
    /// the device passcode. nil: not refused (or no such hardware).
    @MainActor public static var refused: UnlockMethod? { forced == nil ? Device.now.refused : nil }

    // MARK: The device read, kept

    /// What LocalAuthentication said about this device, read once and kept. `canEvaluatePolicy` is a synchronous call
    /// to the system's authentication service, so it is read only when no request is pending: at launch before the
    /// first one, after each one finishes, and on a real return (`AppLock` calls `refresh`).
    public struct Device: Sendable, Equatable {
        public var current: UnlockMethod
        public var hardware: UnlockMethod?
        public var refused: UnlockMethod?
        public var canAuthenticate: Bool

        /// How many times LocalAuthentication was asked (tests).
        @MainActor public private(set) static var readCount = 0
        @MainActor private static var value: Device?

        public static func read() -> Device {
            let bio = LAContext()
            var error: NSError?
            let ok = bio.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
            let type = from(bio.biometryType)
            let code = error.map { LAError.Code(rawValue: $0.code) } ?? nil
            return Device(current: ok ? type : .passcode,
                          hardware: type == .passcode ? nil : type,
                          refused: ok ? nil : UnlockMethod.refused(code: code, type: bio.biometryType),
                          canAuthenticate: LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil))
        }

        /// The kept read (made now if there is none yet).
        @MainActor public static var now: Device { value ?? refresh() }

        /// Read again and keep it. Only when no Face ID / passcode request is pending.
        @MainActor @discardableResult public static func refresh() -> Device {
            readCount += 1
            let v = read()
            value = v
            return v
        }
    }

    /// The rule behind `refused`: LocalAuthentication reports `biometryNotAvailable` for the biometrics policy while
    /// `biometryType` still names the hardware.
    public static func refused(code: LAError.Code?, type: LABiometryType) -> UnlockMethod? {
        guard code == .biometryNotAvailable else { return nil }
        let m = from(type)
        return m == .passcode ? nil : m
    }

    public static func from(_ type: LABiometryType) -> UnlockMethod {
        switch type {
        case .faceID: .faceID
        case .touchID: .touchID
        case .opticID: .opticID
        default: .passcode
        }
    }

    /// The method's name as Apple writes it; "Passcode" when there is none.
    public var name: String {
        switch self {
        case .faceID: "Face ID"
        case .touchID: "Touch ID"
        case .opticID: "Optic ID"
        case .passcode: "Passcode"
        }
    }

    /// The SF Symbol for the method.
    public var symbol: String {
        switch self {
        case .faceID: "faceid"
        case .touchID: "touchid"
        case .opticID: "opticid"
        case .passcode: "lock.fill"
        }
    }

    // MARK: Sentences

    /// The setting's name: "Require Face ID", "Require Touch ID", "Require Passcode".
    public var settingName: String { "Require \(name)" }
    public var unlockButton: String { "Unlock with \(name)" }
    public var turnOffAlertTitle: String { "Turn Off \(settingName)?" }
    public var turnOnRow: String { "Turn On \(settingName)" }
    public var settingOffText: String { "\(settingName) is off." }
    /// The system prompt's reason when the setting is turned on or off.
    public func setRequiredReason(_ on: Bool) -> String {
        "\(on ? "Turn on" : "Turn off") \(settingName) for \(Self.appName)."
    }

    /// "Face ID" / "your passcode", for the middle of a sentence.
    public var inSentence: String { self == .passcode ? "your passcode" : name }

    public var refusedText: String {
        "\(name) is off for \(Self.appName), so it uses your passcode. To use \(name), turn it on in Settings > \(Self.appName)."
    }

    public func securityFooter(relockAfter: RelockInterval) -> String {
        "Asks for \(inSentence) when \(Self.appName) opens and \(relockAfter.footerPhrase)."
    }

    /// No passcode on the device. `hardware`: what the device could set up as well (nil: passcode only).
    public static func noPasscodeSetup(hardware: UnlockMethod?) -> String {
        if let h = hardware { return "Set up a passcode and \(h.name) in Settings" }
        return "Set up a passcode in Settings"
    }
    public static func noPasscodeText(hardware: UnlockMethod?) -> String {
        "This device has no passcode, so \(hardware?.name ?? "the lock") can’t be used. \(noPasscodeSetup(hardware: hardware))."
    }
    public static func notEnrolledText(hardware: UnlockMethod?) -> String {
        if let h = hardware { return "Set up \(h.name) in Settings, or use the passcode." }
        return "Use the passcode."
    }
    public static func lockoutText(hardware: UnlockMethod?) -> String {
        if let h = hardware { return "\(h.name) is locked. Use the passcode." }
        return "Use the passcode."
    }
}
