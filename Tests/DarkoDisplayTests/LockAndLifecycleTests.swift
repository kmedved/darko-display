// darko-display (MIT). The app lock over every layout, and the session's lock-gated foreground (UI blueprint §12).
// Carbon Tier 1: one lock for the whole app (every window's session locks with it; two lock screens ask once; one
// window leaving isn't the app leaving), a locked return through `setLocked` (the screen may sleep, the Mac's sound
// stops), and the Mac's copies held back behind the lock. Fable review: a window's session is built once, as the
// window appears (SwiftUI's throwaway copies of `SessionWindow` build no session, register nothing with the lock and
// browse nothing), and the cover's lock asks the system exactly once.
import DarkoCore
@testable import DarkoDisplay
import DarkoSync
import DuoDerived
import SillPosture
import SwiftUI
import Testing
import UIKit

@MainActor
@Suite("Lock and lifecycle", .serialized)
struct LockAndLifecycleTests {
    @Test("The lock covers the Duo's cover display, and the picture pauses behind it")
    func lockCoversTheCover() async throws {
        let model = Fixtures.model()
        let presentation = SessionPresentationModel(model: model, layout: .pad)
        let (lock, auth) = Fixtures.lockedLock()
        #expect(lock.locked)
        let knownDuo = UserDefaults.standard.object(forKey: RootRouter.knownDuoKey)
        defer { UserDefaults.standard.set(knownDuo, forKey: RootRouter.knownDuoKey) }

        // The cover, as the harness's stand-in reports it: hinge closed, no fold.
        let root = RootRouter(model: model, presentation: presentation, lock: lock, canvasOverride: Fixtures.canvas)
            .coordinateSpace(.named(DuoPosture.displaySpace))
            .environment(\.duoEnvironment, DuoEnvironment(hinge: .closed, source: .standIn(nil)))
            .environment(\.scenePhase, .active)
        let r = Rendered(root, size: Fixtures.coverSize)
        defer { r.close() }
        await r.settle(10)

        // On a phone the closed hinge is the Duo's cover. An iPad stays an iPad whatever posture it reports
        // (`ClientLayoutResolver.deviceForm`: iPad by idiom), and the lock must cover it just the same.
        let expected: ClientLayout = UIDevice.current.userInterfaceIdiom == .pad ? .pad : .duoCover
        #expect(presentation.layout == expected)
        let overlay = try #require(r.probe("darko.lockOverlay"), "probes: \(r.probes)")
        #expect(overlay.frame.approximatelyEquals(CGRect(origin: .zero, size: Fixtures.coverSize)),
                "lock overlay at \(overlay.frame)")
        #expect(presentation.pictureLocked)
        #expect(!model.inputGate.isOpen)
        // The one automatic request went out, and was refused: still locked.
        #expect(auth.requests == 1)
        #expect(lock.locked)
    }

    @Test("LockedView fills a laptop-posture display")
    func lockedViewFillsTheDisplay() async throws {
        let (lock, _) = Fixtures.lockedLock()
        let r = Rendered(LockedView(lock: lock).darkoProbe("darko.locked.test"), size: Fixtures.laptopSize)
        defer { r.close() }
        await r.settle()
        let probe = try #require(r.probe("darko.locked.test"))
        #expect(probe.frame.approximatelyEquals(CGRect(origin: .zero, size: Fixtures.laptopSize)))
    }

    @Test("A new session model starts locked: nothing dials or syncs until the lock first reports")
    func newModelStartsLocked() {
        let model = Fixtures.model()
        #expect(model.locked)
        #expect(!model.directory.started)
        var dials = 0
        model.dialHook = { _, _ in
            dials += 1
            return true
        }
        model.host = "192.0.2.12"
        model.connect()
        #expect(dials == 0)
        #expect(!model.inputGate.isOpen)
        #expect(!model.directory.started)

        // The lock is off: its first report (RootRouter's initial onChange) opens the model, which dials what waited
        // and starts the directory.
        model.setLocked(false)
        #expect(!model.locked)
        #expect(dials == 1)
        #expect(model.directory.started)
    }

    @Test("Coming back while locked never redials; unlocking does")
    func foregroundWhileLockedNeverRedials() {
        let model = Fixtures.model()
        model.setLocked(false) // the window's lock is off
        var dials: [(String, UInt16)] = []
        model.dialHook = { host, port in
            dials.append((host, port))
            return true
        }
        model.host = "192.0.2.10"
        model.connect()
        #expect(dials.count == 1)
        #expect(model.phase == .connecting)

        // Away long enough that iOS ended the session.
        model.didEnterBackground()
        model.backgroundTimeExpired()
        #expect(model.resumeOnForeground)
        #expect(model.phase == .idle)

        // Back, but the lock is up: nothing dials, the gate stays shut.
        model.willEnterForeground(locked: true)
        #expect(dials.count == 1)
        #expect(!model.inputGate.isOpen)
        model.willEnterForeground(locked: true)
        #expect(dials.count == 1)

        // Unlocked: the session is dialled again, once.
        model.unlocked()
        #expect(dials.count == 2)
        #expect(dials.last?.0 == "192.0.2.10")
        #expect(!model.resumeOnForeground)
    }

    @Test("Connecting behind the lock waits for the unlock")
    func connectBehindTheLockWaits() {
        let model = Fixtures.model()
        var dials = 0
        model.dialHook = { _, _ in
            dials += 1
            return true
        }
        model.setLocked(false)
        model.setLocked(true)
        model.host = "192.0.2.11"
        model.connect()
        #expect(dials == 0)
        model.setLocked(false)
        #expect(dials == 1)
    }

    @Test("The privacy cover is up whenever the scene isn't active")
    func privacyCoverRule() {
        #expect(PrivacyCover.isShown(scenePhase: .inactive, lockCoverShown: false))
        #expect(PrivacyCover.isShown(scenePhase: .background, lockCoverShown: false))
        #expect(PrivacyCover.isShown(scenePhase: .active, lockCoverShown: true))
        #expect(!PrivacyCover.isShown(scenePhase: .active, lockCoverShown: false))
    }

    @Test("The posture bridge: the fold goes across for the laptop and down for the book")
    func postureBridge() {
        let laptop = RootRouter.postureInput(DuoPosture(hinge: .partiallyOpen, fold: Fixtures.laptopFold),
                                             size: Fixtures.laptopSize)
        #expect(laptop.pose == .laptop)
        #expect(laptop.horizontalBand == Fixtures.laptopFold)
        #expect(laptop.verticalBand == nil)
        let book = RootRouter.postureInput(DuoPosture(hinge: .partiallyOpen, fold: Fixtures.bookFold),
                                           size: Fixtures.bookSize)
        #expect(book.pose == .book)
        #expect(book.verticalBand == Fixtures.bookFold)
        let cover = RootRouter.postureInput(DuoPosture(hinge: .closed), size: Fixtures.coverSize)
        #expect(cover.pose == .closedUpright)
        #expect(cover.hingeReported)
        let phone = RootRouter.postureInput(.unknown, size: Fixtures.phonePortraitSize)
        #expect(phone.pose == .unknown)
        #expect(!phone.hingeReported)
    }

    @Test("A verified host goes into the directory; another key at its address is surfaced, not replaced")
    func directoryRecordsAndSurfacesConflicts() throws {
        let model = Fixtures.model()
        let directory = model.directory
        let address = HostDirectoryModel.address(host: "192.0.2.20", port: 4433)
        let fpA = String(repeating: "a", count: 64), fpB = String(repeating: "b", count: 64)
        #expect(directory.recordConnection(fingerprint: fpA, name: "Studio", address: address, prefs: .empty).isEmpty)
        #expect(directory.hosts.count == 1)
        let conflicts = directory.recordConnection(fingerprint: fpB, name: "Impostor", address: address, prefs: .empty)
        #expect(conflicts.map(\.fp) == [fpA])
        #expect(directory.hosts.contains { $0.fp == fpA })
        // Refused, not saved beside it: one address never belongs to two entries.
        #expect(!directory.hosts.contains { $0.fp == fpB })
        #expect(directory.hosts.count == 1)
        #expect(HostDirectoryModel.address(host: "100.101.1.2", port: 4433).kind == .tailscale)
        #expect(HostDirectoryModel.address(host: "studio.tail1234.ts.net", port: 4433).kind == .magicDNS)
    }

    @Test("Key changed: an address compares by pin key, so another letter case can't be saved under a new key")
    func directoryConflictsComparePinKeys() {
        let model = Fixtures.model()
        let directory = model.directory
        let fpA = String(repeating: "a", count: 64), fpB = String(repeating: "b", count: 64)
        let saved = HostDirectoryModel.address(host: "Studio.local", port: 4433)
        #expect(directory.recordConnection(fingerprint: fpA, name: "Studio", address: saved, prefs: .empty).isEmpty)

        // The same address, typed in another case with a trailing dot, verified under another key: refused.
        let typed = HostDirectoryModel.address(host: "STUDIO.LOCAL.", port: 4433)
        #expect(typed.pinKey == saved.pinKey)
        let conflicts = directory.recordConnection(fingerprint: fpB, name: "Impostor", address: typed, prefs: .empty)
        #expect(conflicts.map(\.fp) == [fpA])
        #expect(directory.hosts.map(\.fp) == [fpA])
        #expect(directory.hosts.first?.addrs.map(\.pinKey) == ["studio.local:4433"])

        // The saved key at the re-cased address keeps one entry with one address.
        #expect(directory.recordConnection(fingerprint: fpA, name: "Studio", address: typed, prefs: .empty).isEmpty)
        #expect(directory.hosts.count == 1)
        #expect(directory.hosts.first?.addrs.map(\.pinKey) == ["studio.local:4433"])

        // Another port is another address: saved under the new key.
        let otherPort = HostDirectoryModel.address(host: "studio.local", port: 4434)
        #expect(directory.recordConnection(fingerprint: fpB, name: "Other", address: otherPort, prefs: .empty).isEmpty)
        #expect(directory.hosts.contains { $0.fp == fpB })
    }

    // MARK: Carbon Tier 1: one lock for every window

    @Test("Back in front behind the lock: through setLocked, so the screen may sleep and the Mac's sound stops")
    func lockedReturnGoesThroughSetLocked() {
        let model = Fixtures.model()
        model.setLocked(false)
        #expect(!model.soundAppLocked)
        model.didEnterBackground()
        model.holdsAwake = true // the session kept the screen awake before it left
        model.willEnterForeground(locked: true)
        #expect(model.locked)
        #expect(!model.holdsAwake, "the lock lets the screen sleep")
        #expect(model.soundAppLocked, "the Mac's sound was told of the lock")
        #expect(!model.inputGate.isOpen)

        // Back again with the lock open (its relock not yet due): the same path opens the session.
        model.didEnterBackground()
        model.willEnterForeground(locked: false)
        #expect(!model.locked)
        #expect(!model.soundAppLocked)
    }

    @Test("The Mac's copies stay out of the clipboard behind the lock, in the background, and only in PiP")
    func copiesHeldBack() {
        #expect(!SessionModel.holdsBackCopies(locked: false, sceneActive: true, onlyInPiP: false))
        #expect(SessionModel.holdsBackCopies(locked: true, sceneActive: true, onlyInPiP: false))
        #expect(SessionModel.holdsBackCopies(locked: false, sceneActive: false, onlyInPiP: false))
        #expect(SessionModel.holdsBackCopies(locked: false, sceneActive: true, onlyInPiP: true))
    }

    @Test("The app's phase from its windows': any in front is in front, else any inactive, else the background")
    func sharedLockPhase() {
        #expect(SharedAppLock.appPhase([AppLock.ScenePhase]()) == nil)
        #expect(SharedAppLock.appPhase([AppLock.ScenePhase.background, .active]) == .active)
        #expect(SharedAppLock.appPhase([AppLock.ScenePhase.background, .inactive]) == .inactive)
        #expect(SharedAppLock.appPhase([AppLock.ScenePhase.background, .background]) == .background)
    }

    @Test("One lock for every window: one window leaving isn't the app leaving; all away past the relock locks it")
    func sharedLockAcrossWindows() {
        let suite = "darko.tests.lock.sharedLockAcrossWindows"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        var now = Date(timeIntervalSinceReferenceDate: 1_000_000)
        let lock = AppLock(defaults: defaults, authenticator: RefusingAuthenticator(), now: { now },
                           passedForPicture: true)
        #expect(lock.required)
        #expect(!lock.locked)
        let shared = SharedAppLock(lock: lock)
        shared.requestMenuRebuild = {}
        let first = UUID(), second = UUID()
        shared.windowOpened(first, phase: .active, model: Fixtures.model("sharedLockAcrossWindowsA"))
        shared.windowOpened(second, phase: .active, model: Fixtures.model("sharedLockAcrossWindowsB"))

        // One window to the background (Split View, Stage Manager): the app is still in front.
        shared.scenePhaseChanged(window: first, to: .background)
        #expect(lock.backgroundedAt == nil)
        #expect(!lock.privacyCoverShown)

        // Every window away, past the relock, and one comes back: the one lock locks.
        shared.scenePhaseChanged(window: second, to: .background)
        #expect(lock.backgroundedAt != nil)
        now += RelockInterval.default.seconds + 1
        shared.scenePhaseChanged(window: first, to: .active)
        #expect(lock.locked)

        // A closed window's phase no longer counts.
        shared.windowClosed(second)
        #expect(shared.phases[second] == nil)
        #expect(shared.heard == .active)
    }

    @Test("A window's session is built once, as the window appears: SwiftUI's throwaway views build none")
    func sessionWindowBuildsItsSessionOnce() async {
        let suite = "darko.tests.lock.sessionWindowBuildsItsSessionOnce"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let shared = SharedAppLock(lock: AppLock(defaults: defaults, authenticator: RefusingAuthenticator(),
                                                 bypass: true))
        shared.requestMenuRebuild = {}
        let directory = HostDirectoryModel(backend: nil)
        let made = MadeModels()
        let make: @MainActor (HostDirectoryModel) -> SessionModel = { _ in
            let model = Fixtures.model("sessionWindowBuildsItsSessionOnce\(made.models.count)")
            made.models.append(model)
            return model
        }

        // The app's scene content evaluated again and again (it used to be, every 3 s): no session, no lock
        // registration, no browse for any of them.
        for _ in 0..<20 { _ = SessionWindow(directory: directory, appLock: shared, makeModel: make) }
        #expect(made.models.isEmpty)
        #expect(shared.phases.isEmpty)
        #expect(shared.registeredModels == 0)

        // The window appears: one session, registered once, started once.
        let r = Rendered(SessionWindow(directory: directory, appLock: shared, makeModel: make), size: Fixtures.padSize)
        defer { r.close() }
        await r.settle()
        #expect(made.models.count == 1)
        #expect(shared.phases.count == 1)
        #expect(shared.registeredModels == 1)
        #expect(made.models.first?.started == true)

        // The same window's view built again (its parent updated): still that one session.
        for _ in 0..<5 {
            r.host.rootView = SessionWindow(directory: directory, appLock: shared, makeModel: make)
            await r.settle(2)
        }
        #expect(made.models.count == 1)
        #expect(shared.phases.count == 1)
        #expect(shared.registeredModels == 1)
    }

    @Test("Lock Now locks every window's session at once")
    func lockNowLocksEveryWindow() async {
        let suite = "darko.tests.lock.lockNowLocksEveryWindow"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let auth = RefusingAuthenticator()
        let lock = AppLock(defaults: defaults, authenticator: auth, passedForPicture: true)
        let (a, pa) = Fixtures.session(layout: .pad, name: "lockNowLocksEveryWindowA")
        let (b, pb) = Fixtures.session(layout: .pad, name: "lockNowLocksEveryWindowB")
        let ra = Rendered(RootRouter(model: a, presentation: pa, lock: lock, canvasOverride: Fixtures.canvas)
            .coordinateSpace(.named(DuoPosture.displaySpace)), size: Fixtures.laptopSize)
        defer { ra.close() }
        let rb = Rendered(RootRouter(model: b, presentation: pb, lock: lock, canvasOverride: Fixtures.canvas)
            .coordinateSpace(.named(DuoPosture.displaySpace)), size: Fixtures.laptopSize)
        defer { rb.close() }
        await ra.settle()
        await rb.settle()
        #expect(!a.locked)
        #expect(!b.locked)

        lock.lockNow()
        await ra.settle()
        await rb.settle()
        #expect(a.locked)
        #expect(b.locked)
        #expect(!a.inputGate.isOpen)
        #expect(!b.inputGate.isOpen)
        #expect(a.soundAppLocked && b.soundAppLocked)
        // Lock Now is no return: nothing asks by itself.
        #expect(auth.requests == 0)
    }

    @Test("Two windows' lock screens over one lock ask the system once")
    func twoLockScreensAskOnce() async {
        let (lock, auth) = Fixtures.lockedLock()
        let (a, pa) = Fixtures.session(layout: .pad, name: "twoLockScreensAskOnceA")
        let (b, pb) = Fixtures.session(layout: .pad, name: "twoLockScreensAskOnceB")
        let ra = Rendered(RootRouter(model: a, presentation: pa, lock: lock, canvasOverride: Fixtures.canvas)
            .coordinateSpace(.named(DuoPosture.displaySpace))
            .environment(\.scenePhase, .active), size: Fixtures.laptopSize)
        defer { ra.close() }
        let rb = Rendered(RootRouter(model: b, presentation: pb, lock: lock, canvasOverride: Fixtures.canvas)
            .coordinateSpace(.named(DuoPosture.displaySpace))
            .environment(\.scenePhase, .active), size: Fixtures.laptopSize)
        defer { rb.close() }
        await ra.settle(10)
        await rb.settle(10)
        #expect(lock.locked)
        #expect(a.locked)
        #expect(b.locked)
        #expect(auth.requests == 1, "one automatic request for the app, never one per window")
    }
}

/// The sessions a window factory made (`sessionWindowBuildsItsSessionOnce`).
@MainActor
private final class MadeModels {
    var models: [SessionModel] = []
}
