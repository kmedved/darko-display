// Adapted from Duo Desktop app/DuoDesktop/AutoUnlockSection.swift at 8249be0. MIT, Copyright (c) 2026 Ben Thompson.
// darko-display changes (extras blueprint §2.5): one Mac's "Unlock Automatically" in a Form section of
// `MacSettingsSheet`, keyed by that Mac's key fingerprint; saving goes through DuoDerived's `AutoUnlockSetting`
// (only with the app lock on, after a fresh device-owner check, into this device's Keychain only), turning off
// deletes the password at once; a Mac stopped after a confirmed wrong password keeps its switch dimmed until the
// password is saved again; the password field is cleared whatever happens. Fable review: behind the app lock nothing
// here changes (the switch, Save Password Again and Save are off, and turning off is refused: a Mac's saved password
// is never deleted from behind the lock), and the field is cleared as it locks.
import DarkoCore
import DuoDerived
import Foundation
import LocalAuthentication
import SwiftUI

struct AutoUnlockSection: View {
    let fingerprint: String
    let hostName: String
    let vault: any MacPasswordKeeping
    let defaults: UserDefaults
    /// The app lock is on (`AppLock.required`): passwords are only read with its context.
    let appLockOn: Bool
    /// The app lock is up now (the session's `locked`, for a sheet that outlives its window's cover).
    var appLocked = false
    /// The setting or the saved password changed (the session tries again).
    var changed: () -> Void = {}

    @Environment(\.appLocked) private var environmentLocked

    @State private var on = false
    @State private var stopped = false
    @State private var askingPassword = false
    @State private var password = ""
    @State private var busy = false
    @State private var message: String?

    /// Behind the app lock: nothing here changes.
    private var locked: Bool { appLocked || environmentLocked }

    var body: some View {
        Section {
            Toggle("Unlock Automatically", isOn: Binding(get: { on }, set: { wanted in
                guard !locked else { return }
                if wanted { askingPassword = true } else { turnOff() }
            }))
            .disabled(busy || !appLockOn || stopped || locked)
            .accessibilityIdentifier("darko.autoUnlockToggle")
            if stopped {
                Button("Save Password Again…", systemImage: "key") { askingPassword = true }
                    .disabled(busy || !appLockOn || locked)
                    .accessibilityIdentifier("darko.autoUnlockSaveAgain")
            }
            if askingPassword {
                SecureField("Password for “\(hostName)”", text: $password)
                    .textContentType(.password)
                    .submitLabel(.done)
                    .onSubmit(save)
                    .accessibilityIdentifier("darko.autoUnlockPassword")
                HStack {
                    Button("Cancel", role: .cancel) {
                        password = ""
                        askingPassword = false
                    }
                    Spacer()
                    Button("Save", action: save)
                        .disabled(password.isEmpty || busy || locked)
                }
                .buttonStyle(.borderless)
            }
            if let message {
                Text(message).font(.footnote).foregroundStyle(.secondary)
            }
        } header: {
            Text("Unlock")
        } footer: {
            Text(footer)
        }
        .onAppear(perform: refresh)
        .onChange(of: locked) { _, now in
            guard now else { return }
            // Locked: nothing typed here stays on screen behind it.
            password = ""
            askingPassword = false
        }
        .accessibilityIdentifier("darko.autoUnlockSection")
    }

    private var footer: String {
        guard appLockOn else {
            return "Turn on “\(UnlockMethod.current.settingName)” in Darko’s Settings first: the Mac’s password is only read once you’ve unlocked Darko."
        }
        if stopped { return AutoUnlockRules.stoppedNotice }
        return "When this Mac is locked, Darko types its password for you after you unlock Darko. The password stays in this device’s Keychain and never syncs."
    }

    private func refresh() {
        on = AutoUnlockRules.isOn(fingerprint, in: defaults)
        stopped = on && AutoUnlockFailures.isStopped(fingerprint, in: defaults)
    }

    private func save() {
        guard !password.isEmpty, !busy, !locked else { return }
        let typed = password
        password = ""
        busy = true
        message = nil
        Task {
            let result = await AutoUnlockSetting.turnOn(password: typed, fingerprint: fingerprint, hostName: hostName,
                                                        appLockOn: appLockOn, authenticator: LocalDeviceAuthenticator(),
                                                        vault: vault, defaults: defaults)
            busy = false
            askingPassword = false
            message = Self.text(for: result)
            refresh()
            if result == .saved { changed() }
        }
    }

    private func turnOff() {
        // Never from behind the lock: a Mac's saved password isn't deleted by whoever holds the locked device.
        guard Self.mayTurnOff(appLocked: locked) else { return }
        AutoUnlockSetting.turnOff(fingerprint: fingerprint, vault: vault, defaults: defaults)
        askingPassword = false
        password = ""
        message = nil
        refresh()
        changed()
    }

    /// Turning "Unlock Automatically" off (deleting the Mac's saved password) needs the app lock open.
    nonisolated static func mayTurnOff(appLocked: Bool) -> Bool { !appLocked }

    static func text(for result: AutoUnlockSetting.TurnOnResult) -> String? {
        switch result {
        case .saved: nil
        case .appLockOff: "Turn on “\(UnlockMethod.current.settingName)” first."
        case .invalidPassword: "That password can’t be typed on the Mac’s lock screen."
        case .notAuthenticated: "Not saved: this device’s owner wasn’t confirmed."
        case .keychainRefused: "The Keychain didn’t save the password. Try again."
        }
    }
}

/// Mac passwords kept in memory only: the app-hosted tests and the DEBUG launch fakes, never a real session.
@MainActor
final class MemoryPasswordVault: MacPasswordKeeping {
    private var items: [String: Data] = [:]

    init() {}

    func save(_ password: Data, fingerprint: String) -> Bool {
        items[HostFingerprint.canonical(fingerprint)] = password
        return true
    }

    func delete(fingerprint: String) { items[HostFingerprint.canonical(fingerprint)] = nil }

    func read(fingerprint: String, context: LAContext) -> Data? { items[HostFingerprint.canonical(fingerprint)] }

    func has(fingerprint: String) -> Bool { items[HostFingerprint.canonical(fingerprint)] != nil }

    func deleteAll() { items.removeAll() }
}
