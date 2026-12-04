// Darko Viewer: Auto-Unlock on the Mac (extras blueprint §2.2). A saved Mac's password lives in this Mac's Keychain
// (`MacPasswordVault`: this device only, behind user presence, never in iCloud or the directory), keyed by the Host's
// key. The Mac Viewer has no app lock of its own, so Touch ID (or this Mac's password) is asked at the moment of use,
// once per lock of the Host: its evaluated context reads the password for the one request
// (`AutoUnlockController.appLockPassed`) and is invalidated at once. Nothing is sent over a relayed path
// (`AutoUnlockRules.allowOnRelay`), to a key other than the one it was saved for, or on a trust-on-first-use dial.

import AppKit
import DarkoCore
import DarkoSync
import DarkoViewerEngine
import DuoDerived
import GlassActSession
import LocalAuthentication
import SwiftUI

/// The evaluated context while one request reads the password (nil otherwise).
@MainActor
private final class UnlockContextBox {
    var context: LAContext?
}

/// Auto-Unlock for one session with one saved Mac: `DarkoViewerSession`'s `LOCK_STATE` / `UNLOCK_RESULT` in,
/// `UNLOCK_REQUEST` out.
@MainActor
final class MacAutoUnlock {
    let controller: AutoUnlockController
    let hostName: String
    private let box: UnlockContextBox
    private let authenticator = LocalDeviceAuthenticator()
    /// The lock Touch ID was asked for (once per lock: a cancel is not asked again).
    private var askedEpoch: UInt16?
    private var asking = false
    private let log: (String) -> Void

    /// `fingerprint`: the key the dial was pinned to (never empty: a trust-on-first-use dial gets no Auto-Unlock).
    init(fingerprint: String, hostName: String, darko: DarkoViewerSession, viewer: ViewerController,
         log: @escaping (String) -> Void) {
        let box = UnlockContextBox()
        self.box = box
        self.hostName = hostName
        self.log = log
        controller = AutoUnlockController(fingerprint: fingerprint, vault: MacPasswordVault.shared,
                                          context: { box.context }, appLockOn: { true })
        controller.send = { [weak darko] request in
            _ = darko?.sendUnlock(request)
        }
        controller.releaseHeldInput = { [weak viewer] in viewer?.releaseHeldInput() }
        controller.log = log
    }

    /// What to say after something did not unlock, or why nothing was sent.
    var notice: String? { controller.notice }

    /// The Host said hello (its key is proved by then).
    func sessionReady(features: DarkoFeatures, path: AutoUnlockRules.Path, observedFingerprint: String?) {
        controller.sessionReady(features: features, path: path, observedFingerprint: observedFingerprint,
                                trustOnFirstUse: false)
        askIfWaiting()
    }

    /// The Host's `LOCK_STATE`, with the features in force now (both `EXT_HELLO`s) and the path.
    func lockStateArrived(_ state: DarkoLockState, features: DarkoFeatures, path: AutoUnlockRules.Path) {
        controller.hostFeatures = features
        controller.path = path
        controller.lockStateArrived(state)
        askIfWaiting()
    }

    /// The session's packet path changed mid-session (an ICE pair re-selected, a relay took over): the relayed rule
    /// follows it at once. Relayed: nothing is sent (a request still asking for Touch ID is refused when it passes,
    /// and a waiting lock says why). Direct again: a lock still waiting is asked for now, and the relayed notice goes.
    func pathChanged(_ path: AutoUnlockRules.Path) {
        guard controller.path != path else { return }
        controller.path = path
        if path == .direct, controller.notice == AutoUnlockRules.notice(.relayPath, method: .current) {
            controller.dismissNotice()
        }
        controller.tryAutoUnlock() // relayed: a waiting lock says why nothing is sent
        askIfWaiting() // direct: Touch ID for a lock still waiting
    }

    /// Upstream's `HOST_NOTICE` screen lock: a Host that doesn't follow it with `LOCK_STATE` can't auto-unlock.
    func screenLockNoticeArrived(locked: Bool) {
        controller.screenLockNoticeArrived(locked: locked)
    }

    func unlockResultArrived(_ result: DarkoUnlockResult) {
        controller.unlockResultArrived(result)
    }

    func sessionEnded() {
        controller.sessionEnded()
        dropContext()
        askedEpoch = nil
    }

    /// Everything else allows sending (`AutoUnlockRules.decide` says `wait`): Touch ID now, for this lock.
    private func askIfWaiting() {
        guard !asking, let lock = controller.lock, lock.state.isLocked, askedEpoch != lock.epoch else { return }
        let decision = AutoUnlockRules.decide(lock: lock, settingOn: controller.settingOn,
                                              inFlight: controller.inFlight, stopped: controller.stopped,
                                              appLockOn: true, appUnlocked: false,
                                              hostFeature: controller.hostFeatures.contains(.autoUnlock),
                                              path: controller.path, pinMatches: controller.pinMatches)
        guard decision == .wait else { return }
        askedEpoch = lock.epoch
        asking = true
        let reason = "type the saved password into “\(hostName)”"
        Task { [weak self] in
            guard let self else { return }
            let result = await self.authenticator.authenticate(reason: reason)
            self.asking = false
            switch result {
            case .success(let context):
                guard let evaluated = context as? LAContext else {
                    context.invalidate()
                    return
                }
                // Read once, for this request only (`tryAutoUnlock` reads the vault synchronously).
                self.box.context = evaluated
                self.controller.appLockPassed()
                self.dropContext()
            case .failure:
                self.log("unlock: Touch ID wasn’t passed; nothing sent for this lock")
            }
        }
    }

    private func dropContext() {
        box.context?.invalidate()
        box.context = nil
    }
}

// MARK: - The per-Mac setting

/// "Auto-Unlock…" for one saved Mac (Your Macs' context menu): save its password (after Touch ID) or turn it off.
struct AutoUnlockSheet: View {
    let record: HostRecordV1
    let onDone: () -> Void
    @State private var password = ""
    @State private var working = false
    @State private var message: String?
    @State private var isOn: Bool
    @State private var stopped: Bool

    init(record: HostRecordV1, onDone: @escaping () -> Void) {
        self.record = record
        self.onDone = onDone
        let fp = record.fp
        _isOn = State(initialValue: AutoUnlockRules.isOn(fp, in: .standard) && MacPasswordVault.shared.has(fingerprint: fp))
        _stopped = State(initialValue: AutoUnlockFailures.isStopped(fp, in: .standard))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Auto-Unlock “\(record.name)”", systemImage: "lock.open")
                .font(.headline)
            Text("""
                When this Mac is locked, Darko Viewer types its password at the lock screen for you, after Touch ID or \
                your password here. The password stays in this Mac’s Keychain: it’s never synced or sent anywhere \
                else, and never over the internet relay.
                """)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if isOn {
                Label(stopped ? "Stopped after a wrong password" : "On", systemImage: stopped ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .foregroundStyle(stopped ? AnyShapeStyle(.orange) : AnyShapeStyle(.green))
                if stopped {
                    Text(AutoUnlockRules.stoppedNotice)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            SecureField(isOn ? "Save a new password" : "The Mac’s login password", text: $password)
                .textContentType(.password)
                .onSubmit { save() }
                .disabled(working)
            if let message {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if isOn {
                    Button("Turn Off", role: .destructive, action: turnOff)
                        .disabled(working)
                }
                Spacer()
                if working { ProgressView().controlSize(.small) }
                Button("Cancel", role: .cancel, action: finish)
                    .keyboardShortcut(.cancelAction)
                Button(isOn ? "Save Password" : "Turn On", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(password.isEmpty || working)
            }
        }
        .padding(20)
        .frame(width: 420)
    }

    private func save() {
        guard !password.isEmpty, !working else { return }
        working = true
        message = nil
        let typed = password
        password = ""
        Task {
            let result = await AutoUnlockSetting.turnOn(password: typed, fingerprint: record.fp, hostName: record.name,
                                                        appLockOn: true, authenticator: LocalDeviceAuthenticator(),
                                                        vault: MacPasswordVault.shared)
            working = false
            switch result {
            case .saved:
                isOn = true
                stopped = false
                finish()
            case .appLockOff:
                message = "Auto-Unlock needs Touch ID or a password on this Mac."
            case .invalidPassword:
                message = "That password has characters that can’t be typed at a lock screen."
            case .notAuthenticated:
                message = "Touch ID or this Mac’s password is needed to save it."
            case .keychainRefused:
                message = "The Keychain didn’t save the password. Try again."
            }
        }
    }

    private func turnOff() {
        AutoUnlockSetting.turnOff(fingerprint: record.fp, vault: MacPasswordVault.shared)
        isOn = false
        stopped = false
        finish()
    }

    private func finish() {
        password = ""
        onDone()
    }
}
