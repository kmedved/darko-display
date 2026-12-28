// darko-display (MIT). DEBUG launch fakes for the UI tests (and for trying a screen without a Mac): each puts the
// session screen up with no connection (`canvasOverride`) and feeds the session model the Host's answers directly.
//
//   --darko-fake-displays N        N screens side by side (the first shown, at Scale), every switch answered at once:
//                                  "All Screens…" in the Source menu, the map, edge crossing on the trackpad
//   --darko-fake-locked-stays      the Mac is locked, Unlock Automatically is on with a saved password, the Host types
//                                  it and the Mac stays locked: Auto-Unlock stops and says so (`darko.unlockNotice`)
//   --darko-fake-locked            the same Mac, locked, before anything is typed (the cover's password spot)
//   --darko-fake-window-min WxH    a single window (“Preview”) on a Host that sizes windows, which can't get smaller
//                                  than W×H pt: the Per-Window Aa minimum-size line (`darko.windowAaClamp`)
//   --darko-fake-menus             the Mac's menus answered here (`FakeMacMenus`: File with a nested Open Recent
//                                  and a disabled Close, Edit, a 500-item menu with more on the Mac); each press is
//                                  `darko.menus`'s accessibility value
//   --darko-fake-curtain           a Host that offers the Privacy Curtain, lowered; raising it answers at once
//   --darko-fake-window            two windows (“Preview” shared), an agent driving, and a Host that takes composed
//                                  text: the window switcher, Stop Agent and Compose & Send
//   --darko-fake-mic               the same, and an app on the Mac listens to Darko Microphone: "Your Mac is listening",
//                                  then Stop Mic once it is used (this device's own microphone, whose sound goes nowhere)
//   --darko-fake-file STATE        the same as `-window`, on a Host that takes and sends files, with Get from Mac's banner
//                                  in STATE: offered, receiving, ready (a small text file, to share) or notice
//   --darko-fake-picker            the same as `-window`, with the window picker open: Preview used before, Notes, and three apps
//   --darko-fake-recents A[,B…]    the connect screen's Recent addresses, in place of the saved ones (the connect
//                                  screen stays up: no session screen); removing one saves what is left
//
// Read elsewhere (DEBUG too): `-DarkoPiPSupported 1` (Picture in Picture on a device or simulator that says it can't),
// `-DarkoPiPStartAt <seconds>` (starts Picture in Picture that long after it is first offered) and `-DarkoMenuDump 1`
// (each build of the iPad menu bar, printed and shown at the bottom of the window, `darko.menuDump`).
//
// Nothing here is compiled into a release build; nothing is saved (the fakes' defaults are a scratch suite, the
// password vault is in memory).
#if DEBUG
import CoreGraphics
import DarkoCore
import DuoDerived
import Foundation
import LocalAuthentication

@MainActor
enum LaunchFakes {
    static let displaysFlag = "--darko-fake-displays"
    static let lockedStaysFlag = "--darko-fake-locked-stays"
    static let lockedFlag = "--darko-fake-locked"
    static let windowMinFlag = "--darko-fake-window-min"
    static let menusFlag = "--darko-fake-menus"
    static let curtainFlag = "--darko-fake-curtain"
    static let windowFlag = "--darko-fake-window"
    static let pickerFlag = "--darko-fake-picker"
    static let micFlag = "--darko-fake-mic"
    static let recentsFlag = "--darko-fake-recents"
    static let fileFlag = "--darko-fake-file"

    /// The fakes' Mac: its key (any 64 hex digits) and the defaults suite its Auto-Unlock switches live in.
    static let fakeFingerprint = String(repeating: "ab", count: 32)
    static let defaultsSuite = "darko.fakes"
    /// The fake shared window.
    static let fakeWindowID: UInt32 = 4242
    static let fakeWindowApp = "Preview"

    /// A canvas size when a fake asks for the session screen with no connection (`RootRouter.canvasOverride`).
    static var canvasOverride: CGSize? { canvasOverride(for: ProcessInfo.processInfo.arguments) }

    static func canvasOverride(for args: [String]) -> CGSize? {
        if let size = windowMin(args) { return CGSize(width: size.width * 2, height: size.height * 2) }
        if displays(args) != nil || args.contains(lockedStaysFlag) || args.contains(lockedFlag)
            || args.contains(menusFlag) || args.contains(curtainFlag) || args.contains(windowFlag)
            || args.contains(pickerFlag) || args.contains(micFlag) || args.contains(fileFlag) {
            return CGSize(width: 3840, height: 2160)
        }
        return nil
    }

    /// Applies every fake named in `args` to `model` (`SessionModel.applyLaunchArguments`).
    static func apply(_ args: [String], to model: SessionModel) {
        if let count = displays(args) {
            model.multiScreen.fake(displays: count)
            model.applyFake(source: .display(.physical(displayID: model.multiScreen.shownScreenID,
                                                       sizing: .scaleToFit)))
        }
        if args.contains(lockedStaysFlag) {
            model.applyFake(autoUnlock: lockedMac(staysLocked: true))
        } else if args.contains(lockedFlag) {
            model.applyFake(autoUnlock: lockedMac(staysLocked: false))
        }
        if let size = windowMin(args) {
            let w = UInt16(clamping: Int(size.width)), h = UInt16(clamping: Int(size.height))
            model.applyFake(windowAaCaps: DarkoWindowAaCaps(flags: [.accessibility]),
                            state: DarkoWindowAaState(seq: 1, windowID: fakeWindowID, status: .applied,
                                                      flags: [.minClamped], appliedAaX100: 100,
                                                      actualWidth: w, actualHeight: h),
                            windowID: fakeWindowID, app: fakeWindowApp)
        }
        if args.contains(menusFlag) { model.menus.applyFake(FakeMacMenus()) }
        if args.contains(curtainFlag) {
            model.applyFake(curtain: DarkoCurtainState(active: false, status: .off,
                                                       flags: [.locksOnLocalInput, .locksOnLift]))
        }
        if args.contains(windowFlag) || args.contains(pickerFlag) || args.contains(micFlag) || args.contains(fileFlag) {
            model.applyFake(windows: [(fakeWindowID, fakeWindowApp), (fakeWindowID + 1, "Notes")])
            var host = SessionModel.FakeHost(features: [.agentControl, .appLaunch, .humanText],
                                             agentStatus: DarkoAgentStatus(flags: [.active, .allowControl, .canStop],
                                                                           label: "claude"))
            if args.contains(micFlag) {
                host.features.insert(.remoteMic)
                host.remoteMicCaps = DarkoRemoteMicCaps(flags: [.driverInstalled, .listeningNow, .canUse], mode: .ask)
            }
            if args.contains(fileFlag) { host.features.formUnion([.fileDrop, .fileFetch, .inputLease]) }
            model.applyFake(host: host)
        }
        if let state = value(fileFlag, in: args).flatMap(fetched) { model.fileFetch.applyFake(state) }
        if args.contains(pickerFlag) {
            model.applyFake(pickerApps: ["Calendar", "Notes", "Safari"].compactMap {
                DarkoAppEntry(bundleID: "com.apple.\($0)", name: $0)
            })
        }
        if let addresses = recents(args) { model.applyFake(recents: addresses) }
    }

    // MARK: Parsing

    /// "192.0.2.7,studio.local:4500": the addresses in order, blanks dropped.
    static func recents(_ args: [String]) -> [String]? {
        guard let text = value(recentsFlag, in: args) else { return nil }
        let addresses = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return addresses.isEmpty ? nil : addresses
    }

    static func displays(_ args: [String]) -> Int? {
        guard let text = value(displaysFlag, in: args), let n = Int(text), n >= 1 else { return nil }
        return n
    }

    /// "900x700" (or "900×700").
    static func windowMin(_ args: [String]) -> CGSize? {
        guard let text = value(windowMinFlag, in: args) else { return nil }
        let parts = text.lowercased().split(whereSeparator: { $0 == "x" || $0 == "×" })
        guard parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]), w > 0, h > 0 else { return nil }
        return CGSize(width: w, height: h)
    }

    private static func fetched(_ state: String) -> FileFetcher.State? {
        let offer = FileFetcher.Offer(id: 1, name: "Quarterly Report.pdf", size: 2_400_000)
        switch state {
        case "offered": return .offered(offer)
        case "receiving": return .receiving(offer, received: 1_500_000)
        case "ready":
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("Notes from the Mac.txt")
            try? Data("Copied on the Mac.\n".utf8).write(to: url)
            return .ready(url)
        case "notice": return .notice("Copy a file or image on your Mac first.")
        default: return nil
        }
    }

    private static func value(_ flag: String, in args: [String]) -> String? {
        guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    // MARK: The locked Mac

    /// A locked Mac whose Auto-Unlock is on, with a saved password, over a direct path with its pinned key. With
    /// `staysLocked`, the Host types the password and the Mac stays locked (`wrongPassword`): Auto-Unlock stops.
    private static func lockedMac(staysLocked: Bool) -> AutoUnlockController {
        let defaults = UserDefaults(suiteName: defaultsSuite) ?? .standard
        defaults.removePersistentDomain(forName: defaultsSuite)
        let vault = MemoryPasswordVault()
        _ = vault.save(Data("fake-password".utf8), fingerprint: fakeFingerprint)
        AutoUnlockRules.setOn(true, fingerprint: fakeFingerprint, in: defaults)
        let unlock = AutoUnlockController(fingerprint: fakeFingerprint, vault: vault, defaults: defaults,
                                          context: { LAContext() }, appLockOn: { true })
        unlock.send = { [weak unlock] request in
            guard staysLocked, let unlock else { return }
            let id = request.requestID, epoch = request.epoch
            // The Host types the password, then its own check finds the Mac still locked.
            Task { @MainActor in
                unlock.unlockResultArrived(DarkoUnlockResult(requestID: id, epoch: epoch, result: .typed))
                try? await Task.sleep(for: .milliseconds(500))
                unlock.unlockResultArrived(DarkoUnlockResult(requestID: id, epoch: epoch, result: .wrongPassword))
            }
        }
        unlock.sessionReady(features: [.autoUnlock], path: .direct, observedFingerprint: fakeFingerprint,
                            trustOnFirstUse: false)
        unlock.lockStateArrived(DarkoLockState(epoch: 1, state: .locked, canUnlock: true))
        return unlock
    }
}
#endif
