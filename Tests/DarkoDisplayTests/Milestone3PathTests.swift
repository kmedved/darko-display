// darko-display (MIT). Milestone 3 in the iOS app: the nearby links' path rules (USB/AWDL blueprint §4) — a USB
// session's path goes only with its cable, a cable coming or going leaves any other path alone, a link dial's warm
// relay is discarded once it is ready (or cancelled) and taken over when the link fails first, and the route reads
// "Direct · USB" / "Direct · P2P Wi-Fi"; Picture in Picture under App Lock (M3 blueprint §2.3) — off by default, never
// with a relock of Immediately, stopped and erased the moment App Lock locks, stopped at the lease's deadline, and the
// return button locking first when a relock is due (AVKit answered only once the renderer has taken the picture
// away, a gated flush standing in for it); the background with Picture in Picture up never tears the session
// down, and held keys and buttons are let go before that early return; the Privacy Curtain's per-Mac default and the
// DEBUG launch fakes behind the UI tests. Carbon Tiers 1–3: the session covering the picture (the Mac's screen locked)
// stops Picture in Picture and erases it; a session on its cable never moves up to it again; a link that answered while
// the Mac's user decides is never refused; a Direct Wireless pairing is a link-only dial (no Recent); Tailscale's IPv6
// addresses are Tailscale's and bracketed before a port; the software keyboard's typing takes the band's latches; the
// acknowledgements read in paragraphs. Fable review: another Mac's key on a nearby link refuses the link and goes on
// (never "Key changed"; the direct paths keep it); a failed link with a warm relay tries the remaining LAN and
// Tailscale addresses first; the nearby links hear the session drop; the Source label under Strict Lossless; a saved
// Mac's record is rewritten only when something changed; the app's folders and its 10 newest logs; the capsule's
// auto-hide.
import DarkoCore
@testable import DarkoDisplay
import DarkoDirect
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
    func restoreLocksFirstWhenDue() async {
        let rig = PiPRig()
        rig.pip.willStart()
        rig.lock = .init(required: true, relockSeconds: 60)
        #expect(await rig.restore())
        #expect(rig.locks == 0)
        #expect(rig.sink.flushes.isEmpty)

        rig.lock = .init(required: true, relockSeconds: 60, due: true)
        #expect(await rig.restore())
        #expect(rig.locks == 1)
        #expect(rig.sink.flushes.contains(true))
        #expect(rig.feeder.isRefusing)
    }

    @Test("Return button, relock due: locked and refusing frames at once; AVKit hears back only once the picture is gone")
    func restoreAnswersOnlyAfterTheErase() async {
        let rig = PiPRig()
        let gate = RemovalGate()
        rig.sink.removals = gate
        rig.pip.willStart()
        let frame = PiPFrameFeederTests.solid(width: 8, height: 8)
        #expect(rig.feeder.push(frame) == .enqueued) // the desktop, showing in the PiP window
        rig.lock = .init(required: true, relockSeconds: 60, due: true)

        let answered = TestSignal()
        rig.pip.restoreUserInterface { answer in
            gate.log.record("answered \(answer)")
            answered.fire()
        }
        // Before anything is awaited: App Lock locked, every new frame refused, AVKit not answered.
        #expect(rig.locks == 1)
        #expect(rig.feeder.isRefusing)
        #expect(rig.feeder.push(frame) == .refused)
        #expect(!answered.hasFired)

        // The restore's own erase (after the lock's at-once ones) reaches the renderer, still taking the picture away.
        let awaited = gate.issued + 1
        await gate.waitUntilIssued(awaited)
        for _ in 0..<20 { await Task.yield() }
        #expect(!answered.hasFired, "AVKit answered while the PiP window still showed the desktop")
        #expect(rig.feeder.push(frame) == .refused)
        #expect(rig.sink.samples.count == 1, "nothing new reached the renderer")

        gate.open()
        await answered.wait()
        let events = gate.log.events
        let removed = events.firstIndex(of: "removed \(awaited)")
        let answer = events.firstIndex(of: "answered true")
        #expect(removed != nil && answer != nil, "\(events)")
        if let removed, let answer { #expect(removed < answer, "\(events)") }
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

    @Test("The Recents fake keeps the connect screen up and lists its addresses, in order, unsaved")
    func recentsFakeSeedsTheConnectScreen() {
        #expect(LaunchFakes.canvasOverride(for: [LaunchFakes.recentsFlag, "192.0.2.77"]) == nil)
        #expect(LaunchFakes.recents([LaunchFakes.recentsFlag, "192.0.2.77, studio.local:4500,"])
                == ["192.0.2.77", "studio.local:4500"])
        #expect(LaunchFakes.recents([LaunchFakes.recentsFlag, " , "]) == nil)
        #expect(LaunchFakes.recents([]) == nil)
        let model = Fixtures.model()
        model.applyFake(recents: ["192.0.2.77"])
        #expect(model.recents == ["192.0.2.77"])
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

    @Test("Recents preserve and parse IPv6 literals, bracketed IPv6:port, legacy pre-upgrade IPv6:port, IPv4:port, and hostnames")
    func recentsHandleIPv6AndPorts() {
        let bareV6 = "fd7a:115c:a1e0::1"
        #expect(SessionModel.formatRecent(host: bareV6, port: 4433) == bareV6)
        #expect(SessionModel.formatRecent(host: bareV6, port: 5480) == "[\(bareV6)]:5480")
        #expect(SessionModel.formatRecent(host: "[\(bareV6)]", port: 5480) == "[\(bareV6)]:5480")
        #expect(SessionModel.formatRecent(host: "100.69.33.52", port: 4433) == "100.69.33.52")
        #expect(SessionModel.formatRecent(host: "100.69.33.52", port: 5480) == "100.69.33.52:5480")

        let parsedBareV6 = SessionModel.parseRecent(bareV6)
        #expect(parsedBareV6.host == bareV6 && parsedBareV6.port == "4433")

        let parsedBracketedPort = SessionModel.parseRecent("[\(bareV6)]:5480")
        #expect(parsedBracketedPort.host == bareV6 && parsedBracketedPort.port == "5480")

        let parsedBracketedDefault = SessionModel.parseRecent("[\(bareV6)]")
        #expect(parsedBracketedDefault.host == bareV6 && parsedBracketedDefault.port == "4433")

        // Pre-upgrade unbracketed custom-port IPv6 (e.g. saved by 889b941 with 5-digit port): invalid as full IPv6,
        // valid IPv6 prefix + valid port -> cleanly recovered.
        let legacyFiveDigit = SessionModel.parseRecent("\(bareV6):57334")
        #expect(legacyFiveDigit.host == bareV6 && legacyFiveDigit.port == "57334")

        // Ambiguous pre-upgrade string (`fd7a:115c:a1e0::1:8080` is syntactically valid IPv6 on its own):
        // prefer a known/saved endpoint match over guessing.
        let ambiguous = "\(bareV6):8080"
        let matchedSaved = SessionModel.parseRecent(ambiguous, knownEndpoints: [(bareV6, 8080)])
        #expect(matchedSaved.host == bareV6 && matchedSaved.port == "8080")
        let matchedKnownKey = SessionModel.parseRecent(ambiguous, knownHostKeys: ["\(bareV6):8080"])
        #expect(matchedKnownKey.host == bareV6 && matchedKnownKey.port == "8080")
        let unknownAmbiguous = SessionModel.parseRecent(ambiguous)
        #expect(unknownAmbiguous.host == ambiguous && unknownAmbiguous.port == "4433")

        let parsedV4Port = SessionModel.parseRecent("100.69.33.52:5480")
        #expect(parsedV4Port.host == "100.69.33.52" && parsedV4Port.port == "5480")

        let parsedHost = SessionModel.parseRecent("mac-studio.taild8f5ba.ts.net")
        #expect(parsedHost.host == "mac-studio.taild8f5ba.ts.net" && parsedHost.port == "4433")
    }

    // MARK: Carbon Tiers 1–3

    @Test("Covered by the session (the Mac's screen locked): Picture in Picture is erased, stopped and fed nothing")
    func coveredStopsAndErases() {
        let rig = PiPRig()
        var covered = false
        rig.pip.conditions = { .init(connected: true, streaming: true, pictureCame: true, covered: covered) }
        rig.pip.refresh()
        rig.pip.willStart()
        #expect(rig.pip.state.active)
        var erasedFirst = false
        rig.controller.onStop = { [sink = rig.sink] in erasedFirst = sink.flushes.contains(true) }

        covered = true
        rig.pip.refresh()
        #expect(rig.pip.covered)
        #expect(rig.controller.stops >= 1)
        #expect(erasedFirst, "the PiP window is erased before AVKit is asked to stop")
        #expect(rig.feeder.isRefusing)
        #expect(rig.feeder.push(PiPFrameFeederTests.solid(width: 8, height: 8)) == .refused)
        #expect(!rig.pip.offered)

        // Uncovered (the Mac unlocked): frames are taken again.
        covered = false
        rig.pip.refresh()
        #expect(!rig.pip.covered)
        #expect(!rig.feeder.isRefusing)
    }

    @Test("Covered and App Lock: the feeder refuses while either holds")
    func coveredAndAppLockBothRefuse() {
        let rig = PiPRig()
        var covered = true
        rig.pip.conditions = { .init(connected: true, streaming: true, pictureCame: true, covered: covered) }
        rig.pip.refresh()
        rig.pip.setAppLocked(true)
        rig.pip.setAppLocked(false) // App Lock opens, the Mac is still locked
        #expect(rig.feeder.isRefusing)
        covered = false
        rig.pip.refresh()
        #expect(!rig.feeder.isRefusing)
    }

    #if DEBUG // `applyFake(curtain:)`
    @Test("The Mac's screen locked (the curtain under its lock screen) covers Picture in Picture")
    func macLockCoversPiP() {
        let model = Fixtures.model()
        #expect(!model.macPictureLocked)
        #expect(!model.pipConditions.covered)
        model.applyFake(curtain: DarkoCurtainState(active: true, status: .active))
        #expect(!model.pipConditions.covered)
        model.applyFake(curtain: DarkoCurtainState(active: true, status: .locked))
        #expect(model.macPictureLocked)
        #expect(model.pipConditions.covered)
    }
    #endif

    @Test("A session already on its cable never moves up to it again; elsewhere the usual conditions hold")
    func noMoveUpOnTheCable() {
        func may(_ route: SessionModel.Route?, locked: Bool = false, pip: Bool = false) -> Bool {
            SessionModel.mayMoveUpToCable(route: route, inSession: true, savedMac: true, locked: locked,
                                          sceneActive: true, pipActive: pip)
        }
        #expect(!may(.link(.usb)))
        #expect(may(.link(.peerToPeer)))
        #expect(may(.direct(.lan)))
        #expect(may(.relay))
        #expect(!may(.relay, locked: true))
        #expect(!may(.relay, pip: true))
        #expect(!SessionModel.mayMoveUpToCable(route: .relay, inSession: true, savedMac: false, locked: false,
                                               sceneActive: true, pipActive: false))
    }

    @Test("A link that reached the Mac while its user decides is never refused; one that never answered is")
    func linkAwaitingApprovalIsNotRefused() {
        #expect(SessionModel.linkAnsweredAwaitingApproval(wasInSession: false, awaitingApproval: true,
                                                          presentedKey: nil))
        #expect(SessionModel.linkAnsweredAwaitingApproval(wasInSession: false, awaitingApproval: false,
                                                          presentedKey: "ab"))
        #expect(!SessionModel.linkAnsweredAwaitingApproval(wasInSession: false, awaitingApproval: false,
                                                           presentedKey: nil))
        #expect(!SessionModel.linkAnsweredAwaitingApproval(wasInSession: true, awaitingApproval: false,
                                                           presentedKey: "ab"))
    }

    @Test("A Direct Wireless pairing is a link-only dial: its Bonjour name goes into no Recent")
    func pairingIsLinkOnly() {
        let model = Fixtures.model()
        model.setLocked(false)
        var dials: [String] = []
        model.dialHook = { host, _ in
            dials.append(host)
            return true
        }
        let before = model.recents
        model.choose(direct: DirectRow(service: "studio-p2p", name: "Studio", match: .pairing))
        #expect(dials == ["Studio"])
        #expect(model.linkOnlyDial)
        #expect(model.recents == before)
        model.cancel()

        // A typed address afterwards is an ordinary dial again, and goes into Recent.
        model.host = "192.0.2.30"
        model.hostKey = ""
        model.connect()
        #expect(dials == ["Studio", "192.0.2.30"])
        #expect(!model.linkOnlyDial)
        #expect(model.recents.first == "192.0.2.30")
        model.cancel()
    }

    @Test("Tailscale's IPv6 prefix reads as Tailscale, and an IPv6 address is bracketed before its port")
    func tailscaleIPv6() {
        let v6 = HostDirectoryModel.address(host: "fd7a:115c:a1e0::1", port: 4433)
        #expect(v6.kind == .tailscale)
        #expect(HostDirectoryModel.address(host: "100.101.1.2", port: 4433).kind == .tailscale)
        #expect(HostDirectoryModel.address(host: "studio.tail1234.ts.net", port: 4433).kind == .magicDNS)
        #expect(HostDirectoryModel.address(host: "192.168.1.20", port: 4433).kind == .lan)

        let fp = String(repeating: "cd", count: 32)
        let other = HostAddress(kind: .tailscale, host: "fd7a:115c:a1e0::1", port: 5480)
        let record = HostRecordV1(fp: fp, name: "Studio", addrs: [other], editedAt: Date())
        #expect(HostDirectoryModel.addressLine(record) == "[fd7a:115c:a1e0::1]:5480")
        let two = HostRecordV1(fp: fp, name: "Studio", addrs: [v6, HostDirectoryModel.address(host: "192.168.1.20",
                                                                                               port: 4433)],
                               editedAt: Date())
        #expect(HostDirectoryModel.addressLine(two) == "192.168.1.20 +1")
        #expect(HostDirectoryModel.addressLine(HostRecordV1(fp: fp, name: "Studio", addrs: [], editedAt: Date()))
            == "No address")
    }

    @Test("Typing on the software keyboard takes the band's latches: ⌘ latched, then “c” typed, is ⌘C")
    func softwareTypingTakesTheLatches() {
        let sink = RecordingSink()
        let keys = MacKeyboardEngine(sink: sink)
        let command = MacModifier.command
        let commandCode = Int(command.keyCode ?? 55)
        keys.tapModifier(command)
        keys.softwareKey(code: 8, down: true, flags: 0)
        keys.softwareKey(code: 8, down: false, flags: 0)
        #expect(sink.events.map(\.kind) == [InputKind.keyDown, InputKind.keyDown, InputKind.keyUp, InputKind.keyUp],
                "\(sink.events)")
        #expect(sink.events.map(\.x) == [commandCode, 8, 8, commandCode], "\(sink.events)")
        #expect(UInt32(truncatingIfNeeded: sink.events[1].a) & command.eventFlags != 0, "⌘ rides the C")
        #expect(keys.latch(of: command) == .off, "a once latch is used up by the key")
        #expect(keys.held.isEmpty)

        // No latch: the typing's own flags (⇧ for a capital) go as they came.
        let shift = MacModifier.shift.eventFlags
        keys.softwareKey(code: 0, down: true, flags: shift)
        keys.softwareKey(code: 0, down: false, flags: shift)
        #expect(sink.events.suffix(2).map(\.x) == [0, 0])
        #expect(sink.events.suffix(2).allSatisfy { UInt32(truncatingIfNeeded: $0.a) == shift })
    }

    // MARK: Fable review: the paths after a link fails

    @Test("Another Mac's key on a nearby link is “not that Mac” for a pinned dial; elsewhere it is Key changed")
    func wrongKeyOnALink() {
        #expect(SessionModel.wrongKeyMeansAnotherMac(route: .link(.usb), pinned: true, linkOnly: false))
        #expect(SessionModel.wrongKeyMeansAnotherMac(route: .link(.peerToPeer), pinned: true, linkOnly: false))
        // A Direct Wireless row dialed on its own: its pin is that row's own, and it has no other path.
        #expect(!SessionModel.wrongKeyMeansAnotherMac(route: .link(.peerToPeer), pinned: true, linkOnly: true))
        // Trust on first use has no key to compare.
        #expect(!SessionModel.wrongKeyMeansAnotherMac(route: .link(.usb), pinned: false, linkOnly: false))
        // Direct, Tailscale and relay dials reach the Mac's own address or room: the real alert.
        #expect(!SessionModel.wrongKeyMeansAnotherMac(route: .direct(.lan), pinned: true, linkOnly: false))
        #expect(!SessionModel.wrongKeyMeansAnotherMac(route: .direct(.tailscale), pinned: true, linkOnly: false))
        #expect(!SessionModel.wrongKeyMeansAnotherMac(route: .relay, pinned: true, linkOnly: false))
        #expect(!SessionModel.wrongKeyMeansAnotherMac(route: nil, pinned: true, linkOnly: false))
    }

    @Test("A failed link with a warm relay tries the remaining LAN and Tailscale addresses before the relay")
    func remainingDirectBeforeTheStandby() {
        #expect(SessionModel.linkFailover(remainingDirect: 2, warmStandby: true) == .directFirst)
        #expect(SessionModel.linkFailover(remainingDirect: 0, warmStandby: true) == .standby)
        #expect(SessionModel.linkFailover(remainingDirect: 2, warmStandby: false) == .redial)
        #expect(SessionModel.linkFailover(remainingDirect: 0, warmStandby: false) == .redial)

        let lan = HostAddress(kind: .lan, host: "192.168.1.20")
        let tailscale = HostAddress(kind: .tailscale, host: "100.101.1.2")
        let magic = HostAddress(kind: .magicDNS, host: "studio.tail1234.ts.net")
        let wifi = NetworkSnapshot(status: .satisfied, interfaces: [.wifi])
        let cellular = NetworkSnapshot(status: .satisfied, interfaces: [.cellular])
        // USB comes first in the plan: every address is still to try, LAN first, then Tailscale and MagicDNS.
        #expect(SessionModel.directAddresses(after: .usb, addresses: [tailscale, lan, magic], network: wifi)
            == [lan, tailscale, magic])
        // Direct Wireless comes after the LAN addresses: Tailscale and MagicDNS are left.
        #expect(SessionModel.directAddresses(after: .peerToPeer, addresses: [tailscale, lan, magic], network: wifi)
            == [tailscale, magic])
        // On cellular there is no LAN to try.
        #expect(SessionModel.directAddresses(after: .usb, addresses: [lan, tailscale], network: cellular)
            == [tailscale])
        #expect(SessionModel.directAddresses(after: .usb, addresses: [], network: wifi).isEmpty)
    }

    @Test("A pinned dial meeting another Mac's key on a link moves on without “Key changed”; a direct path keeps it")
    func wrongKeyOnALinkMovesOn() {
        let model = SessionModel.testing(name: "wrongKeyOnALinkMovesOn", idleDirectLinks: true,
                                         startsControllers: false)
        model.setLocked(false)
        let pinned = String(repeating: "ab", count: 32), other = String(repeating: "cd", count: 32)
        model.host = "192.0.2.41"
        model.hostKey = pinned
        model.connect()
        #expect(model.controller != nil)
        #expect(model.directLinks?.isConnected == true)

        #if DEBUG // `applyFake(route:)`: the dial is over a USB link now
        model.applyFake(route: .link(.usb))
        model.controller?.onHostKeyChanged?(pinned, other)
        #expect(model.notice == nil, "no Key changed for a link: \(String(describing: model.notice))")
        #expect(model.controller == nil)
        #expect(model.phase != .idle, "the dial goes on")
        #expect(model.directLinks?.isConnected == false)
        model.cancel()
        #endif

        // Over its own address the same key is the real alert.
        model.connect()
        let direct = if case .direct? = model.route { true } else { false }
        #expect(direct, "route \(String(describing: model.route))")
        model.controller?.onHostKeyChanged?(pinned, other)
        #expect(model.notice?.kind == .problem)
        #expect(model.controller == nil)
        #expect(model.phase == .idle)
        #expect(model.directLinks?.isConnected == false)
        model.notice = nil
    }

    @Test("A session that fails or drops tells the nearby links it is no longer connected")
    func dropResetsTheLinksConnected() {
        let model = SessionModel.testing(name: "dropResetsTheLinksConnected", idleDirectLinks: true,
                                         startsControllers: false)
        model.setLocked(false)
        model.host = "192.0.2.42"
        model.hostKey = String(repeating: "ef", count: 32)
        model.connect()
        #expect(model.directLinks?.isConnected == true)
        model.controller?.onConnectionFailed?()
        #expect(model.controller == nil)
        // Not connected: Direct Wireless may browse again (`NearbyPolicy`), while the redial waits.
        #expect(model.directLinks?.isConnected == false)
        model.cancel()
        #expect(model.directLinks?.isConnected == false)
    }

    // MARK: Fable review: the Source label, the directory, the app's folders, the capsule

    @Test("Under Strict Lossless a Scale Source is shown (and named) as Native; every other Source as itself")
    func effectiveSourceUnderStrict() {
        let scale = SourceSelection.display(.physical(displayID: 2, sizing: .scaleToFit))
        #expect(SourceMenu.effective(scale, strictLossless: true) == .display(.physical(displayID: 2, sizing: .native)))
        #expect(SourceMenu.title(SourceMenu.effective(scale, strictLossless: true)) == "Native")
        #expect(SourceMenu.effective(scale, strictLossless: false) == scale)
        let fitted = SourceSelection.display(.fitted(aa: 1.5))
        #expect(SourceMenu.effective(fitted, strictLossless: true) == fitted)
        #expect(SourceMenu.effective(.window(id: 7), strictLossless: true) == .window(id: 7))
        #expect(SourceMenu.effective(.display(.physical(displayID: nil, sizing: .native)), strictLossless: true)
            == .display(.physical(displayID: nil, sizing: .native)))
    }

    @Test("Connecting again to a saved Mac with nothing new rewrites nothing; a change is written")
    func directoryWritesOnlyChanges() async throws {
        let model = Fixtures.model()
        let directory = model.directory
        let fp = String(repeating: "e", count: 64)
        let address = HostDirectoryModel.address(host: "192.0.2.50", port: 4433)
        #expect(directory.recordConnection(fingerprint: fp, name: "Studio", address: address, prefs: .empty).isEmpty)
        let first = try #require(directory.hosts.first { $0.fp == fp })
        try await Task.sleep(for: .milliseconds(20)) // past `editedAt`'s millisecond

        #expect(directory.recordConnection(fingerprint: fp, name: "Studio", address: address, prefs: .empty).isEmpty)
        let again = try #require(directory.hosts.first { $0.fp == fp })
        #expect(again == first, "nothing changed: not rewritten (editedAt \(first.editedAt) → \(again.editedAt))")

        var prefs = HostPrefs.empty
        prefs.view = "follow"
        #expect(directory.recordConnection(fingerprint: fp, name: "Studio", address: address, prefs: prefs).isEmpty)
        let changed = try #require(directory.hosts.first { $0.fp == fp })
        #expect(changed.editedAt > first.editedAt)
        #expect(changed.prefs == prefs)
    }

    @Test("The app keeps its files in “Darko Display”: a “Glass Act” folder's items move once, never over newer ones")
    func appFolderMigration() throws {
        #expect(AppPaths.folderName == "Darko Display", "Info.plist GlassActAppFolder")
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("darko-tests-folders-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: base) }
        let old = base.appendingPathComponent("Glass Act"), new = base.appendingPathComponent("Darko Display")
        try fm.createDirectory(at: old, withIntermediateDirectories: true)
        try fm.createDirectory(at: new, withIntermediateDirectories: true)
        try Data("old key".utf8).write(to: old.appendingPathComponent("viewer-identity.p12"))
        try Data("old pins".utf8).write(to: old.appendingPathComponent("known_host_keys"))
        try Data("new pins".utf8).write(to: new.appendingPathComponent("known_host_keys"))

        #expect(AppFolderMigration.move(from: old, to: new) == 1)
        #expect(try Data(contentsOf: new.appendingPathComponent("viewer-identity.p12")) == Data("old key".utf8))
        // Never over one already there; the old one stays, and so does its folder.
        #expect(try Data(contentsOf: new.appendingPathComponent("known_host_keys")) == Data("new pins".utf8))
        #expect(fm.fileExists(atPath: old.appendingPathComponent("known_host_keys").path))

        // Once it is empty, the old folder goes.
        try fm.removeItem(at: old.appendingPathComponent("known_host_keys"))
        #expect(AppFolderMigration.move(from: old, to: new) == 0)
        #expect(!fm.fileExists(atPath: old.path))
        #expect(AppFolderMigration.move(from: old, to: new) == 0)
    }

    @Test("Only the 10 newest session logs are kept, never this launch's, and nothing else is touched")
    func sessionLogPruning() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("darko-tests-logs-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let logs = (1...13).map { String(format: "viewer-20261201-%06d.log", $0) }
        for name in logs + ["notes.txt"] {
            #expect(fm.createFile(atPath: dir.appendingPathComponent(name).path, contents: Data()))
        }
        // The oldest is "this launch's" here: kept whatever its place.
        let deleted = SessionLogFiles.prune(in: dir, keep: 10, except: dir.appendingPathComponent(logs[0]))
        #expect(Set(deleted) == [logs[1], logs[2]])
        let left = Set(try fm.contentsOfDirectory(atPath: dir.path))
        #expect(left == Set(logs[3...] + [logs[0], "notes.txt"]))
        #expect(SessionLogFiles.kept == 10)
        #expect(AppPaths.logsDirectory.path.hasSuffix("Logs/Darko Display"))
    }

    @Test("The floating capsule hides after its idle time in a session, never with something over it, and comes back")
    func controlsAutoHide() async {
        let hide = ControlsAutoHide(enabled: true)
        hide.delay = .milliseconds(40)
        hide.assistiveTechnologyRunning = { false }
        var may = true
        hide.mayHide = { may }
        hide.capsuleFrame = CGRect(x: 100, y: 10, width: 600, height: 52)

        // No session: it stays.
        hide.sessionLive(false)
        #expect(!hide.armed)
        // In a session, nothing touched: hidden after its idle time.
        hide.sessionLive(true)
        #expect(hide.armed)
        try? await Task.sleep(for: .milliseconds(200))
        #expect(hide.hidden)
        // The pill brings it back, and the clock starts again.
        hide.show()
        #expect(!hide.hidden)
        #expect(hide.armed)

        // A touch on the capsule (its menus may open) stops the clock; one on the picture starts it again.
        hide.touchBegan(at: CGPoint(x: 200, y: 30))
        #expect(!hide.armed)
        try? await Task.sleep(for: .milliseconds(150))
        #expect(!hide.hidden)
        hide.touchBegan(at: CGPoint(x: 400, y: 500))
        #expect(hide.armed)

        // Something presented over it: it waits; once that closes, the clock starts again.
        hide.presentationChanged(shown: true)
        #expect(!hide.armed)
        try? await Task.sleep(for: .milliseconds(150))
        #expect(!hide.hidden)
        hide.presentationChanged(shown: false)
        #expect(hide.armed)
        // The clock running out while it may not hide (the lock came up meanwhile, say): it stays.
        may = false
        try? await Task.sleep(for: .milliseconds(150))
        #expect(!hide.hidden)
        may = true

        // Hide Controls: at once. The session ending shows it again.
        hide.hideNow()
        #expect(hide.hidden)
        hide.sessionLive(false)
        #expect(!hide.hidden)

        // VoiceOver or Switch Control running: never armed.
        let assisted = ControlsAutoHide(enabled: true)
        assisted.assistiveTechnologyRunning = { true }
        assisted.mayHide = { true }
        assisted.sessionLive(true)
        #expect(!assisted.armed)
        // Off (the UI tests, the launch fakes): never by itself, though Hide Controls still hides it.
        let off = ControlsAutoHide(enabled: false)
        off.mayHide = { true }
        off.sessionLive(true)
        #expect(!off.armed)
        off.hideNow()
        #expect(off.hidden)

        #expect(!ControlsAutoHide.enabledForLaunch(arguments: [], environment: ["XCTestConfigurationFilePath": "x"]))
        #expect(!ControlsAutoHide.enabledForLaunch(arguments: ["Darko", "--uitesting"], environment: [:]))
        #expect(!ControlsAutoHide.enabledForLaunch(arguments: ["Darko", "-DarkoNoLock", "1"], environment: [:]))
        #expect(!ControlsAutoHide.enabledForLaunch(arguments: ["Darko", "--darko-fake-displays", "2"],
                                                   environment: [:]))
        #expect(ControlsAutoHide.enabledForLaunch(arguments: ["Darko"], environment: [:]))
    }

    @Test("The acknowledgements read in paragraphs, blank lines between")
    func acknowledgementsParagraphs() {
        let text = "Glass Act\nMIT License\r\n\r\nDuo Desktop\nMIT\n\n\n  \n\nSill\n"
        #expect(AcknowledgementsView.paragraphs(text) == ["Glass Act\nMIT License", "Duo Desktop\nMIT", "Sill"])
        // The app carries its notices (scripts/xcode/bundle-notices.sh); a bundle without them says so.
        #expect(AcknowledgementsView.bundledText().contains("MIT"))
        #expect(AcknowledgementsView.bundledText(Bundle(for: FakePiPController.self)).contains("aren’t in this build"))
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

    /// AVKit's restore as its delegate asks for it: the answer, once given.
    func restore() async -> Bool {
        await withCheckedContinuation { c in
            pip.restoreUserInterface { c.resume(returning: $0) }
        }
    }
}
