// darko-display (MIT). Milestone 3 in the iOS app: the nearby links' path rules (USB/AWDL blueprint §4) — a USB
// session's path goes only with its cable, a cable coming or going leaves any other path alone, a link dial's warm
// relay is discarded once it is ready (or cancelled) and taken over when the link fails first, and the route reads
// "Direct · USB" / "Direct · P2P Wi-Fi"; Picture in Picture under App Lock (M3 blueprint §2.3) — off by default, never
// with a relock of Immediately, stopped and erased the moment App Lock locks, stopped at the lease's deadline, and the
// return button locking first when a relock is due; the background with Picture in Picture up never tears the session
// down, and held keys and buttons are let go before that early return; the Privacy Curtain's per-Mac default and the
// DEBUG launch fakes behind the UI tests.
import DarkoCore
@testable import DarkoDisplay
import DarkoRelay
import DarkoSync
import DuoDerived
import Foundation
import GlassActTransport
import Testing

@MainActor
@Suite("Milestone 3", .serialized)
struct Milestone3PathTests {
    // MARK: The path after a network change

    @Test("A USB session's path goes only with its cable; a cable alone never moves another path")
    func networkChangeAndTheCable() {
        let wifi = NetworkSnapshot(status: .satisfied, interfaces: [.wifi])
        let wifiWired = NetworkSnapshot(status: .satisfied, interfaces: [.wifi, .wiredEthernet])
        let cellularWired = NetworkSnapshot(status: .satisfied, interfaces: [.cellular, .wiredEthernet])
        let cellular = NetworkSnapshot(status: .satisfied, interfaces: [.cellular])

        // USB: the wired interface went, so did the path.
        #expect(SessionModel.networkChangeNeedsNewPath(route: .link(.usb), dialing: false, from: wifiWired, to: wifi))
        // USB: Wi-Fi to cellular with the cable still in: the cable's path stands.
        #expect(!SessionModel.networkChangeNeedsNewPath(route: .link(.usb), dialing: false, from: wifiWired,
                                                        to: cellularWired))
        // Any other path: plugging or unplugging the cable alone changes nothing (DirectLinks moves up to it).
        #expect(!SessionModel.networkChangeNeedsNewPath(route: .direct(.lan), dialing: false, from: wifi, to: wifiWired))
        #expect(!SessionModel.networkChangeNeedsNewPath(route: .direct(.lan), dialing: false, from: wifiWired, to: wifi))
        #expect(!SessionModel.networkChangeNeedsNewPath(route: .relay, dialing: false, from: wifiWired, to: wifi))
        // …but the other interfaces changing still does, cable or not.
        #expect(SessionModel.networkChangeNeedsNewPath(route: .direct(.lan), dialing: false, from: wifiWired,
                                                       to: cellularWired))
        #expect(SessionModel.networkChangeNeedsNewPath(route: .link(.peerToPeer), dialing: false, from: wifi,
                                                       to: cellular))
        // No session and no selection: nothing to move.
        #expect(!SessionModel.networkChangeNeedsNewPath(route: nil, dialing: false, from: wifiWired, to: wifi))
    }

    // MARK: The warm relay beside a link dial

    @Test("Ready: the warm relay is discarded, nothing refused")
    func standbyDiscardedWhenReady() {
        var standby = LinkStandby<String, String>()
        #expect(standby.adopt("usb|Studio|en2", standby: "relay-1") == nil)
        #expect(standby.isPending)
        #expect(standby.ready() == "relay-1")
        #expect(!standby.isPending)
        // Once ready, a later failure is an ordinary one: no candidate to refuse, no relay to take over.
        #expect(standby.failed() == nil)
    }

    @Test("Failed before ready: the candidate to refuse, and the warm relay to fail over to")
    func standbyTakesOverOnFailure() throws {
        var standby = LinkStandby<String, String>()
        standby.adopt("p2p|Studio|awdl0", standby: "relay-2")
        let first = standby.failed()
        let failed = try #require(first)
        #expect(failed.candidate == "p2p|Studio|awdl0")
        #expect(failed.standby == "relay-2")
        #expect(!standby.isPending)

        // No relay was connected beside it: refuse the link and redial in full.
        standby.adopt("usb|Studio|en2", standby: nil)
        let second = standby.failed()
        let bare = try #require(second)
        #expect(bare.candidate == "usb|Studio|en2")
        #expect(bare.standby == nil)
    }

    @Test("Cancelled or superseded: the warm relay is discarded")
    func standbyDiscardedWhenCancelled() {
        var standby = LinkStandby<String, String>()
        standby.adopt("usb|Studio|en2", standby: "relay-3")
        #expect(standby.cancelled() == "relay-3")
        #expect(standby.failed() == nil)
        // A new link dial over an old one hands back the old relay, to discard.
        standby.adopt("usb|Studio|en2", standby: "relay-4")
        #expect(standby.adopt("p2p|Studio|awdl0", standby: "relay-5") == "relay-4")
        #expect(standby.ready() == "relay-5")
    }

    // MARK: The route in words

    #if DEBUG // `applyFake(route:)`
    @Test("A USB link reads “Direct · USB” and isn't away; Direct Wireless reads “Direct · P2P Wi-Fi”, sound as away")
    func linkRoutesInWords() {
        let model = Fixtures.model()
        model.applyFake(route: .link(.usb))
        model.applyPath(PacketPathInfo(kind: .usb, isRemotePath: false))
        #expect(model.pathLabel == "Direct · USB")
        #expect(!model.darko.isAway)
        #expect(ConnectionInfo.routeSymbol(model.route) == "cable.connector")

        model.applyFake(route: .link(.peerToPeer))
        model.applyPath(PacketPathInfo(kind: .peerToPeer, isRemotePath: false))
        #expect(model.pathLabel == "Direct · P2P Wi-Fi")
        // AWDL hops channels: the sound's jitter target allows for it.
        #expect(model.darko.isAway)
        #expect(ConnectionInfo.routeSymbol(model.route) == "wifi")
    }
    #endif

    // MARK: Picture in Picture and App Lock

    @Test("Off by default (App Store 2.5.4); on, a qualifying window is offered to iOS")
    func offeredOnlyWhenTurnedOn() {
        let empty = UserDefaults(suiteName: "darko.tests.pip.default")!
        empty.removePersistentDomain(forName: "darko.tests.pip.default")
        #expect(!DarkoPictureInPicture.isSwitchOn(empty))

        let off = PiPRig(switchOn: false, name: "offeredOnlyWhenTurnedOnOff")
        #expect(!off.pip.offered)
        #expect(off.controller.starts == 0)

        let on = PiPRig(name: "offeredOnlyWhenTurnedOnOn")
        #expect(on.pip.offered)
        #expect(on.controller.canStartPictureInPictureAutomaticallyFromInline)
        #expect(on.controller.starts == 0, "a release build never starts it itself")

        // The settings sheet's switch: saved, and every window looks again.
        on.pip.setSwitch(false)
        #expect(!on.pip.offered)
        #expect(!on.controller.canStartPictureInPictureAutomaticallyFromInline)
    }

    @Test("Settings say why Picture in Picture is off: Immediately, or a device without it; else the cover's limit")
    func settingsFootnote() {
        let method = UnlockMethod.current
        #expect(SettingsSheet.pipFooter(supported: true, blocked: true, method: method).contains("Immediately"))
        #expect(SettingsSheet.pipFooter(supported: false, blocked: false, method: method).contains("can’t show"))
        #expect(SettingsSheet.pipFooter(supported: true, blocked: false, method: method).contains("app switcher"))
    }

    @Test("Never offered while App Lock relocks Immediately")
    func notWithImmediately() {
        let rig = PiPRig()
        rig.lock = .init(required: true, relockSeconds: 0)
        rig.pip.refresh()
        #expect(!rig.pip.offered)
        rig.lock = .init(required: true, relockSeconds: 60)
        rig.pip.refresh()
        #expect(rig.pip.offered)
    }

    @Test("App Lock locking erases the PiP window, then stops Picture in Picture, and feeds nothing more")
    func appLockStopsAndErases() {
        let rig = PiPRig()
        rig.pip.willStart()
        #expect(rig.pip.state.active)
        var erasedFirst = false
        rig.controller.onStop = { [sink = rig.sink] in erasedFirst = sink.flushes.contains(true) }

        rig.pip.setAppLocked(true)
        #expect(rig.controller.stops >= 1)
        #expect(erasedFirst, "the PiP window is erased before AVKit is asked to stop")
        #expect(rig.feeder.isRefusing)
        #expect(rig.feeder.push(PiPFrameFeederTests.solid(width: 8, height: 8)) == .refused)
        #expect(!rig.pip.offered)
    }

    @Test("Under App Lock, Picture in Picture stops at backgroundedAt + relock − 1 s; the feeder refuses from then on")
    func leaseStopsBeforeTheRelock() {
        let rig = PiPRig()
        let backgrounded = rig.clock.now
        rig.lock = .init(required: true, relockSeconds: 60, backgroundedAt: backgrounded)
        rig.pip.refresh()
        #expect(rig.pip.offered)
        rig.pip.willStart()
        rig.pip.appDidEnterBackground()
        #expect(rig.controller.stops == 0)

        rig.clock.advance(58.5)
        rig.pip.tick()
        #expect(rig.controller.stops == 0)
        #expect(!rig.feeder.isRefusing)

        rig.clock.advance(0.5) // backgrounded + 59 s
        // The feeder's own check is synchronous: refused before any timer fires.
        #expect(rig.feeder.isRefusing)
        rig.pip.tick()
        #expect(rig.controller.stops == 1)
        #expect(rig.sink.flushes.contains(true))
    }

    @Test("The PiP window's return button with a relock due locks and erases before the app comes back")
    func restoreLocksFirstWhenDue() {
        let rig = PiPRig()
        rig.pip.willStart()
        rig.lock = .init(required: true, relockSeconds: 60)
        #expect(rig.pip.restoreUserInterface())
        #expect(rig.locks == 0)
        #expect(rig.sink.flushes.isEmpty)

        rig.lock = .init(required: true, relockSeconds: 60, due: true)
        #expect(rig.pip.restoreUserInterface())
        #expect(rig.locks == 1)
        #expect(rig.sink.flushes.contains(true))
        #expect(rig.feeder.isRefusing)
    }

    // MARK: The background with Picture in Picture

    #if DEBUG // `applyFake(route:)`
    @Test("Picture in Picture up: the background lets go of held input, then leaves the session alone")
    func backgroundWithPiPActive() {
        // Without it, a relayed session is closed in the background and chosen again on return.
        let plain = Fixtures.model("backgroundWithPiPActivePlain")
        plain.applyFake(route: .relay)
        plain.didEnterBackground()
        #expect(plain.resumeOnForeground)

        let model = Fixtures.model()
        model.applyFake(route: .relay)
        var released = 0
        model.onReleaseHeldInput = { released += 1 }
        model.pip.willStart()
        #expect(model.pip.state.active)

        model.didEnterBackground()
        #expect(released == 1, "held keys and buttons are let go before the early return")
        #expect(!model.inputGate.isOpen)
        #expect(!model.resumeOnForeground)
        #expect(model.route == .relay)
        // iOS's background time ending doesn't end it either: the playback keeps the app running.
        model.backgroundTimeExpired()
        #expect(!model.resumeOnForeground)
        #expect(model.route == .relay)
    }

    @Test("Picture in Picture offered: the background lets go of held input and waits for it to start")
    func backgroundWithPiPOffered() {
        let model = Fixtures.model()
        model.settingsDefaults.set(true, forKey: DarkoPictureInPicture.settingKey)
        let controller = FakePiPController()
        model.pip.makeController = { _ in controller }
        model.pip.conditions = { .init(connected: true, streaming: true, pictureCame: true) }
        let sink = FeederSink()
        model.pip.attach(feeder: sink.feeder())
        model.pip.refresh()
        #expect(model.pip.offered)

        model.applyFake(route: .relay)
        var released = 0
        model.onReleaseHeldInput = { released += 1 }
        model.didEnterBackground()
        #expect(released == 1)
        #expect(!model.inputGate.isOpen)
        // Not torn down yet: AVKit may still start it (`PiPPolicy.startSettle`).
        #expect(!model.resumeOnForeground)
        #expect(model.route == .relay)
        model.willEnterForeground(locked: false) // back before the settle: nothing to resume
        #expect(!model.resumeOnForeground)
    }
    #endif

    // MARK: The Privacy Curtain

    @Test("The curtain switch does nothing without a Host that offers it")
    func curtainNeedsTheHost() {
        let model = Fixtures.model()
        #expect(!model.curtainAvailable)
        #expect(!model.setCurtain(true))
        #expect(!model.curtainWanted)
    }

    @Test("A saved Mac's curtain-on-connect is stored with its record, and off leaves the record without it")
    func curtainOnConnectIsSaved() throws {
        let model = Fixtures.model()
        let directory = model.directory
        let fp = String(repeating: "c", count: 64)
        let address = HostDirectoryModel.address(host: "192.0.2.40", port: 4433)
        #expect(directory.recordConnection(fingerprint: fp, name: "Studio", address: address, prefs: .empty).isEmpty)
        #expect(try #require(directory.hosts.first).curtainOnConnect == nil)
        directory.setCurtainOnConnect(for: fp, true)
        #expect(try #require(directory.hosts.first).curtainOnConnect == true)
        directory.setCurtainOnConnect(for: fp, false)
        #expect(try #require(directory.hosts.first).curtainOnConnect == nil)
    }

    #if DEBUG
    @Test("The fake curtain answers at once and says so")
    func fakeCurtainAnswers() {
        let model = Fixtures.model()
        model.applyFake(curtain: DarkoCurtainState(active: false, status: .off, flags: [.locksOnLocalInput]))
        #expect(model.curtainAvailable)
        #expect(CurtainControl.statusLine(model.curtainState, wanted: model.curtainWanted) == "Off")
        #expect(model.setCurtain(true))
        #expect(model.curtainWanted)
        #expect(model.curtainState?.active == true)
        #expect(CurtainControl.statusLine(model.curtainState, wanted: true) == "Up")
        #expect(model.setCurtain(false))
        #expect(model.curtainState?.active == false)
    }

    @Test("The M3 launch fakes put the session screen up")
    func launchFakesShowTheSession() {
        #expect(LaunchFakes.canvasOverride(for: [LaunchFakes.menusFlag]) != nil)
        #expect(LaunchFakes.canvasOverride(for: [LaunchFakes.curtainFlag]) != nil)
        #expect(LaunchFakes.canvasOverride(for: []) == nil)
    }
    #endif

    @Test("A manually raised curtain survives same-Mac redials (USB move-up / failover) and clears on disconnect, host change, or takenBack")
    func curtainRedialMemoryBehavior() {
        let macA = String(repeating: "a", count: 64)
        let macB = String(repeating: "b", count: 64)
        var mem = CurtainRedialMemory()

        // First connect to Mac A with saved default off: stays off.
        mem.dialWillStart(hostKey: macA)
        let first = mem.shouldRaiseOnConnect(savedDefault: false)
        #expect(!first)
        // User manually raises the curtain.
        mem.recordChoice(true, hostKey: macA)
        // USB move-up / failover ends session keeping choice, then redials Mac A.
        mem.sessionEnded(keepChoice: true)
        mem.dialWillStart(hostKey: macA)
        let afterMoveUp = mem.shouldRaiseOnConnect(savedDefault: false)
        let repeatSameDial = mem.shouldRaiseOnConnect(savedDefault: false)
        #expect(afterMoveUp)
        #expect(!repeatSameDial, "only once per dial")

        // Someone at the Mac unlocks locally (`takenBack`): next redial must NOT raise even if savedDefault is true.
        let taken = DarkoCurtainState(seq: 0, active: false, status: .takenBack)
        let synced = mem.curtainStateArrived(taken)
        #expect(synced == false)
        mem.sessionEnded(keepChoice: true)
        mem.dialWillStart(hostKey: macA)
        let afterTakenBack = mem.shouldRaiseOnConnect(savedDefault: true)
        #expect(!afterTakenBack)

        // Explicit Disconnect clears the run choice so next Connect honors savedDefault again.
        mem.sessionEnded(keepChoice: false)
        mem.dialWillStart(hostKey: macA)
        let afterDisconnect = mem.shouldRaiseOnConnect(savedDefault: true)
        #expect(afterDisconnect)

        // Manual raise on Mac A does NOT leak when dialing Mac B.
        mem.recordChoice(true, hostKey: macA)
        mem.sessionEnded(keepChoice: true)
        mem.dialWillStart(hostKey: macB)
        let onOtherMac = mem.shouldRaiseOnConnect(savedDefault: false)
        #expect(!onOtherMac)
    }
}

// MARK: - Picture in Picture without AVKit

/// AVKit's controller, recorded.
@MainActor
final class FakePiPController: PiPControlling {
    var canStartPictureInPictureAutomaticallyFromInline = false
    private(set) var starts = 0
    private(set) var stops = 0
    private(set) var invalidations = 0
    var onStop: (() -> Void)?

    func startPictureInPicture() { starts += 1 }

    func stopPictureInPicture() {
        onStop?()
        stops += 1
    }

    func invalidatePlaybackState() { invalidations += 1 }
}

/// One window's Picture in Picture with a fake controller, a recorded feeder, App Lock as the test sets it and a
/// clock the test moves; the session qualifies (connected, streaming, its picture came).
@MainActor
final class PiPRig {
    let pip: DarkoPictureInPicture
    let controller = FakePiPController()
    let sink: FeederSink
    let feeder: PiPFrameFeeder
    let clock: TestClock
    var lock = DarkoPictureInPicture.AppLockInfo()
    private(set) var locks = 0

    init(switchOn: Bool = true, name: String = #function) {
        let suite = "darko.tests.pip.\(name.filter { $0.isLetter || $0.isNumber })"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        if switchOn { defaults.set(true, forKey: DarkoPictureInPicture.settingKey) }
        let sink = FeederSink(), clock = TestClock()
        self.sink = sink
        self.clock = clock
        feeder = sink.feeder(now: { clock.now })
        pip = DarkoPictureInPicture(hub: PiPHub(), defaults: defaults, live: false)
        pip.now = { clock.now }
        pip.conditions = { .init(connected: true, streaming: true, pictureCame: true) }
        pip.appLock = { [unowned self] in self.lock }
        pip.lockApp = { [unowned self] in self.locks += 1 }
        pip.makeController = { [controller] _ in controller }
        pip.prepareCategory = {}
        pip.attach(feeder: feeder)
        pip.refresh()
    }
}
