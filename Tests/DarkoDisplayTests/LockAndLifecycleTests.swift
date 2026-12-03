// darko-display (MIT). The app lock over every layout, and the session's lock-gated foreground (UI blueprint §12).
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
        #expect(auth.requests <= 1)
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
}
