import Foundation
import Testing
import os
import GlassActWire
import GlassActCore
import GlassActTransport
import GlassActSession
import DarkoCore
import DuoDerived
import DarkoAudioWire
import DarkoAudioHost
@testable import DarkoHostEngine
@testable import DarkoViewerEngine

// Feature negotiation, Auto-Unlock, All Screens on the bulk stream, per-window Aa, the input freshness lease, and the
// sound's path rules. In the same serialized suite as the others (no two pairs at once).
extension DarkoEngineTests {
    // MARK: Negotiation

    /// `EXT_HELLO` both ways: what is in force is what both sides offer, for each feature bit missing on either side
    /// (the menu bar's and the curtain's: `m3_extHello_menuBarAndCurtainBits`); a feature not in force sends nothing of
    /// its own and its Viewer calls refuse.
    @Test func m2_extHello_intersectsEveryFeatureBit() async throws {
        let bits: [DarkoFeatures] = [.fidelity, .audio, .autoUnlock, .overview, .windowAa, .inputLease]
        #expect(bits.reduce(DarkoFeatures()) { $0.union($1) } == DarkoFeatures(rawValue: 0x3F))
        #expect(DarkoFeatures.all.rawValue == 0x1_5FFF)
        for bit in bits {
            for hostLacks in [true, false] {
                var options = Rig.options
                options.features = hostLacks ? DarkoFeatures.all.subtracting(bit) : .all
                let viewerFeatures: DarkoFeatures = hostLacks ? .all : DarkoFeatures.all.subtracting(bit)
                let want = DarkoFeatures.all.subtracting(bit)
                let label: Comment = "bit \(bit.rawValue) missing on the \(hostLacks ? "Host" : "Viewer")"
                let rig = Rig("hello", options: options, viewerFeatures: viewerFeatures)
                rig.host.sendWindowAaCaps(DarkoWindowAaCaps(flags: [.accessibility]))
                rig.start()
                #expect(await rig.until { rig.viewer.activeFeatures == want && rig.host.activeFeatures == want }, label)
                #expect(rig.viewer.hostFeatures == options.features, label)
                #expect(rig.host.viewerHello?.features == viewerFeatures, label)
                await rig.idle(0.1)
                #expect((rig.toViewer(DarkoInputLease.sub) > 0) == want.contains(.inputLease), label)
                #expect((rig.toViewer(DarkoLockState.sub) > 0) == want.contains(.autoUnlock), label)
                #expect((rig.toViewer(DarkoWindowAaCaps.sub) > 0) == want.contains(.windowAa), label)
                #expect((rig.viewer.lockState != nil) == want.contains(.autoUnlock), label)
                #expect((rig.viewer.windowAaCaps != nil) == want.contains(.windowAa), label)
                // Without the lease nothing is gated; with it, nothing goes until a lease and a presented surface.
                #expect(rig.viewer.inputLeaseOpen == !want.contains(.inputLease), label)
                #expect(rig.send(DarkoInputKind.move) == !want.contains(.inputLease), label)
                if !want.contains(.autoUnlock) {
                    let request = try #require(DarkoUnlockRequest(requestID: 1, epoch: 0, password: Array("pw".utf8)))
                    #expect(!rig.viewer.sendUnlock(request), label)
                }
                if !want.contains(.overview) {
                    #expect(!rig.viewer.requestOverview(DarkoOverviewRequest(seq: 1)), label)
                    #expect(!rig.viewer.cancelOverview(), label)
                }
                if !want.contains(.windowAa) {
                    #expect(!rig.viewer.setWindowAa(DarkoWindowAaSet(seq: 1, windowID: 1, enabled: true, aaX100: 100,
                                                                     paneWidth: 100, paneHeight: 100)), label)
                }
                rig.end()
            }
        }
    }

    // MARK: Auto-Unlock

    /// `LOCK_STATE` after `EXT_HELLO`, at each lock change and on the poll while locked; `UNLOCK_REQUEST` typed
    /// once the field is ready (`typed`, then `unlocked` or `wrongPassword`), refused without typing otherwise; a
    /// malformed `0x21` dropped on either side without its length in any log, and the password never logged.
    @Test func m2_autoUnlock_flowsAndRedaction() async throws {
        let mac = FakeMac()
        let rig = Rig("unlock")
        let service = mac.makeService()
        rig.host.unlockService = service
        var lockStates: [DarkoLockState] = []
        rig.viewer.onLockState = { lockStates.append($0) }
        rig.start()

        // After EXT_HELLO: unlocked.
        #expect(await rig.until { rig.viewer.lockState != nil }, "LOCK_STATE follows EXT_HELLO")
        #expect(rig.viewer.lockState?.state == .unlocked)
        #expect(rig.viewer.lockState?.epoch == 0)

        // Locked, the field not ready yet; then ready, which only the poll can see.
        mac.screen = UnlockLockScreen(locked: true, displayAwake: true, fieldReady: false)
        rig.host.screenLockChanged(true)
        #expect(await rig.until { rig.viewer.lockState?.state == .locked })
        #expect(rig.viewer.lockState?.epoch == 1 && rig.viewer.lockState?.canUnlock == true)
        mac.screen.fieldReady = true
        #expect(await rig.until { rig.viewer.lockState?.state == .lockedReady },
                "the 0.5 s poll while locked reports the field ready")
        let sentWhileSteady = rig.toViewer(DarkoLockState.sub)
        await rig.idle(0.25)
        #expect(rig.toViewer(DarkoLockState.sub) == sentWhileSteady, "the poll sends changes only")

        // The right password: typed once the field has held, then unlocked.
        mac.correctPassword = Array("correct horse".utf8)
        #expect(rig.viewer.sendUnlock(try #require(DarkoUnlockRequest(requestID: 1, epoch: 1,
                                                                      password: Array("correct horse".utf8)))))
        #expect(await rig.until { rig.unlockResults.count == 2 })
        #expect(rig.unlockResults.map(\.result) == [.typed, .unlocked])
        #expect(rig.unlockResults.allSatisfy { $0.requestID == 1 && $0.epoch == 1 })
        #expect(mac.typed == ["correct horse"])
        rig.host.screenLockChanged(false)
        #expect(await rig.until { rig.viewer.lockState?.state == .unlocked })

        // A new lock, a wrong password: typed, then wrong after the check; the key's cooldown follows.
        mac.screen = UnlockLockScreen(locked: true, displayAwake: true, fieldReady: true)
        rig.host.screenLockChanged(true)
        #expect(await rig.until { rig.viewer.lockState?.epoch == 2 })
        #expect(rig.viewer.sendUnlock(try #require(DarkoUnlockRequest(requestID: 2, epoch: 2,
                                                                      password: Array("wrong-pw".utf8)))))
        #expect(await rig.until { rig.unlockResults.count == 4 })
        #expect(rig.unlockResults.suffix(2).map(\.result) == [.typed, .wrongPassword])
        #expect(rig.unlockResults.last?.retryAfterSec == UInt16(UnlockRateLimiter.cooldownAfterWrong))
        #expect(service.consecutiveWrong == 1)
        #expect(await rig.until { rig.viewer.lockState?.reason == .rateLimited },
                "LOCK_STATE after the attempt: rate limited")
        #expect(rig.viewer.lockState?.canUnlock == false && (rig.viewer.lockState?.retryAfterSec ?? 0) > 0)

        // Refused without typing: rate limited, invalid, stale, not locked, and no service at all.
        func ask(_ id: UInt16, epoch: UInt16, _ password: String) async throws -> UnlockResultCode? {
            let before = rig.unlockResults.count
            #expect(rig.viewer.sendUnlock(try #require(DarkoUnlockRequest(requestID: id, epoch: epoch,
                                                                          password: Array(password.utf8)))))
            return await rig.until { rig.unlockResults.count > before } ? rig.unlockResults.last?.result : nil
        }
        #expect(try await ask(3, epoch: 2, "another-pw") == .rateLimited)
        #expect(try await ask(4, epoch: 2, "line\nbreak") == .invalidPassword)
        #expect(try await ask(5, epoch: 1, "old-lock-pw") == .staleEpoch)
        mac.screen.locked = false
        rig.host.screenLockChanged(false)
        #expect(try await ask(6, epoch: 2, "not-locked-pw") == .notLocked)
        rig.host.unlockService = nil
        #expect(try await ask(7, epoch: 2, "no-service-pw") == .unavailable)
        #expect(mac.typed == ["correct horse", "wrong-pw"], "only the two ready requests were typed")

        // A malformed UNLOCK_REQUEST, both ways: dropped, and its length never logged.
        rig.onQueue {
            $0.viewer.sendDarkoExtension(sub: DarkoUnlockRequest.sub, body: Array(repeating: 0x41, count: 17))
            $0.host.sendDarkoExtension(sub: DarkoUnlockRequest.sub, body: Array(repeating: 0x42, count: 9))
        }
        #expect(await rig.until {
            !rig.hostLog.lines(with: "malformed").isEmpty && !rig.viewerLog.lines(with: "malformed").isEmpty
        })
        #expect(rig.hostLog.lines(with: "malformed") == ["darko: malformed UNLOCK_REQUEST dropped"])
        #expect(rig.viewerLog.lines(with: "malformed") == ["darko: malformed UNLOCK_REQUEST dropped"])
        let everything = rig.hostLog.all + rig.viewerLog.all
        for secret in ["correct horse", "wrong-pw", "another-pw", "line\nbreak", "old-lock-pw", "not-locked-pw",
                       "no-service-pw"] {
            #expect(!everything.contains { $0.contains(secret) }, "never logged")
        }

        // Every printed form is redacted.
        let request = try #require(DarkoUnlockRequest(requestID: 9, epoch: 1, password: Array("hunter2".utf8)))
        #expect(String(describing: request) == "<redacted>")
        #expect(String(reflecting: request) == "<redacted>")
        #expect(String(describing: UnlockRequestBox(request)) == "<redacted>")
        #expect(!String(describing: DarkoExtMessage.unlockRequest(request)).contains("hunter2"))
        #expect(lockStates.map(\.epoch).contains(2))
        rig.end()
    }

    /// An `UNLOCK_REQUEST` on a relayed path is `unavailable` at once; one waiting for the lock screen types nothing
    /// if the Host's setting goes off, the path becomes relayed, or the session ends meanwhile (the end cancels it).
    @Test func m2_autoUnlock_rechecksAfterTheTypingGate() async throws {
        let mac = FakeMac()
        let rig = Rig("unlockGate")
        let service = mac.makeService()
        rig.host.unlockService = service
        rig.start()
        #expect(await rig.until { rig.viewer.lockState != nil })
        mac.screen = UnlockLockScreen(locked: true, displayAwake: true, fieldReady: true)
        rig.host.screenLockChanged(true)
        #expect(await rig.until { rig.viewer.lockState?.state == .lockedReady })
        func ask(_ id: UInt16, _ password: String) throws {
            #expect(rig.viewer.sendUnlock(try #require(DarkoUnlockRequest(requestID: id, epoch: 1,
                                                                          password: Array(password.utf8)))))
        }
        /// Asks, and holds the service at the typing gate's next wait.
        func askAndHold(_ id: UInt16, _ password: String) async throws -> Gate {
            let hold = Gate()
            mac.holdWaits = hold
            try ask(id, password)
            #expect(await rig.until { hold.waiters == 1 })
            mac.holdWaits = nil
            return hold
        }
        let relayed = PacketPathInfo(kind: .ice, route: .relayed, relayProtocol: .udp, isRemotePath: true)

        // Relayed: refused by the session, the service never asked.
        rig.stream.pathInfo = relayed
        try ask(1, "relayed-pw")
        #expect(await rig.until { rig.unlockResults.count == 1 })
        #expect(rig.unlockResults.last?.result == .unavailable)
        #expect(rig.hostLog.lines(with: "for lock").isEmpty)
        rig.stream.pathInfo = .directUDP
        #expect(await rig.until { !rig.host.isRelayedPath })

        // The setting goes off while the gate waits for the lock screen to settle.
        let settingHold = try await askAndHold(2, "setting-pw")
        mac.settingEnabled = false
        settingHold.open()
        #expect(await rig.until { rig.unlockResults.count == 2 })
        #expect(rig.unlockResults.last?.result == .unavailable && rig.unlockResults.last?.requestID == 2)
        mac.settingEnabled = true

        // The path becomes relayed while the gate waits.
        let pathHold = try await askAndHold(3, "path-pw")
        rig.stream.pathInfo = relayed
        pathHold.open()
        #expect(await rig.until { rig.unlockResults.count == 3 })
        #expect(rig.unlockResults.last?.result == .unavailable && rig.unlockResults.last?.requestID == 3)
        rig.stream.pathInfo = .directUDP
        #expect(await rig.until { !rig.host.isRelayedPath })

        // The session ends while the gate waits: cancelled, nothing typed, nothing answered.
        let endHold = try await askAndHold(4, "gone-pw")
        rig.end()
        endHold.open()
        await rig.idle(0.2)
        #expect(!service.inFlight)
        #expect(rig.toViewer(DarkoUnlockResult.sub) == 3, "its session is gone: no answer")
        #expect(mac.typed.isEmpty, "nothing typed, whatever the reason")
        #expect(rig.hostLog.lines(with: "for lock").count == 3 && service.consecutiveWrong == 0)
    }

    private func unlockAttempt(_ service: HostUnlockService, peer: DarkoPeer, id: UInt16,
                               password: String) async throws -> [UnlockResultCode] {
        let request = try #require(DarkoUnlockRequest(requestID: id, epoch: service.epoch,
                                                      password: Array(password.utf8)))
        var results: [UnlockResultCode] = []
        await service.handle(UnlockRequestBox(request), peer: peer) { results.append($0.result) }
        return results
    }

    @Test func autoUnlockRequiresAnAwakeDisplayAndReadyFieldAtCommit() async throws {
        for displaySleeps in [false, true] {
            let mac = FakeMac(), peer = DarkoPeer(fingerprint: "last-look")
            let service = mac.makeService()
            mac.screen.locked = true
            mac.correctPassword = Array("right".utf8)
            service.lockChanged(locked: true)
            let request = try #require(DarkoUnlockRequest(requestID: 1, epoch: service.epoch,
                                                          password: mac.correctPassword))
            var lastLook: TimeInterval?
            var results: [UnlockResultCode] = []
            await service.handle(UnlockRequestBox(request), peer: peer, stillAllowed: {
                if mac.clock == lastLook {
                    if displaySleeps { mac.screen.displayAwake = false } else { mac.screen.fieldReady = false }
                }
                lastLook = mac.clock
                return true
            }, report: { results.append($0.result) })
            #expect(results == [.notReady] && mac.typed.isEmpty)
            mac.screen.displayAwake = true
            mac.screen.fieldReady = true
            #expect(try await unlockAttempt(service, peer: peer, id: 2, password: "right") == [.typed, .unlocked])
        }
    }

    /// The lock screen takes 10 s to go after the right password (displays waking, FileVault): judged within the
    /// 12 s, `unlocked`, no strike and no cooldown.
    @Test func fable_autoUnlock_slowCorrectUnlockIsNoMiss() async throws {
        let mac = FakeMac()
        let service = mac.makeService()
        mac.screen = UnlockLockScreen(locked: true, displayAwake: true, fieldReady: true)
        service.lockChanged(locked: true)
        mac.correctPassword = Array("right".utf8)
        mac.unlockDelay = 10
        let results = try await unlockAttempt(service, peer: DarkoPeer(fingerprint: "slow-key"), id: 1, password: "right")
        #expect(results == [.typed, .unlocked])
        #expect(service.consecutiveWrong == 0)
        #expect(HostUnlockService.judgedWrongAfter == 12 && AutoUnlockRules.unlockWait > 12)
    }

    /// Past the 12 s the attempt is judged wrong, but a Mac that unlocks within the grace takes it back: the key's
    /// cooldown ends and the next lock may be unlocked again. Long after the grace, the miss stands.
    @Test func fable_autoUnlock_lateUnlockRetractsTheMiss() async throws {
        let mac = FakeMac()
        let service = mac.makeService()
        let peer = DarkoPeer(fingerprint: "late-key")
        mac.screen = UnlockLockScreen(locked: true, displayAwake: true, fieldReady: true)
        service.lockChanged(locked: true)
        mac.correctPassword = Array("right".utf8)
        mac.unlockDelay = 16
        let typedAt = mac.clock
        #expect(try await unlockAttempt(service, peer: peer, id: 1, password: "right") == [.typed, .wrongPassword])
        #expect(service.consecutiveWrong == 1 && service.lockState(for: peer).reason == .rateLimited)
        mac.clock = max(mac.clock, typedAt + 17)   // the lock screen goes
        #expect(!mac.read().locked)
        service.lockChanged(locked: false)
        #expect(service.consecutiveWrong == 0)
        // The next lock: the key may unlock again (no 15-minute cooldown).
        mac.screen.locked = true
        service.lockChanged(locked: true)
        #expect(service.lockState(for: peer).canUnlock)
        mac.unlockDelay = nil
        #expect(try await unlockAttempt(service, peer: peer, id: 2, password: "right") == [.typed, .unlocked])

        // A wrong password, and the Mac unlocked by hand a minute later: the miss stands.
        mac.screen.locked = true
        service.lockChanged(locked: true)
        #expect(try await unlockAttempt(service, peer: peer, id: 3, password: "wrong") == [.typed, .wrongPassword])
        mac.clock += 60
        mac.screen.locked = false
        service.lockChanged(locked: false)
        mac.screen.locked = true
        service.lockChanged(locked: true)
        #expect(!service.lockState(for: peer).canUnlock && service.lockState(for: peer).reason == .rateLimited)
    }

    // MARK: All Screens

    /// Snapshots go on the bulk stream (`0xDB`) only, one chunk per interval, whole or not at all: the darko stream
    /// (`0xDA`) carries nothing but the sound meanwhile; a cancel stops a request mid-thumbnail; a bulk reset aborts
    /// the thumbnail in flight (`OVERVIEW_STATE failed`) and the next goes whole; the virtual and stage displays are
    /// never offered; a locked screen refuses; the session's end stops the pacer.
    @Test func m2_overview_bulkPacedCancelAndReset() async throws {
        let capturer = FakeCapturer(displays: [1, 2, 77, 88], imageBytes: 20_000)
        let made = Log<AudioKey>()
        let rig = Rig("overview", audio: true, capturer: capturer, makeAudioSource: { key, _, queue in
            made.append(key)
            return .source(ToneSource(queue: queue), line: "Audio: a tone (test).")
        })
        rig.host.sendWindowAaCaps(DarkoWindowAaCaps(flags: [.accessibility, .stageEnabled], stageDisplayID: 77))
        rig.host.captureTargetChanged(windowID: 0, sharedDisplayID: 1, virtualDisplayID: 88)
        rig.start()
        #expect(await rig.until(timeout: 20) { rig.playback.packets.count >= 5 }, "the sound flows on the darko stream")
        let packetsBefore = rig.playback.packets.count
        func chunksOf(_ seq: UInt16) -> Int { rig.stream.thumbChunks.count { $0.seq == seq } }

        // One request, every offered display.
        #expect(rig.viewer.requestOverview(DarkoOverviewRequest(seq: 1)))
        #expect(await rig.until { rig.thumbs.count == 2 })
        #expect(rig.thumbs.map(\.displayID) == [1, 2], "the virtual (88) and stage (77) displays are never offered")
        #expect(rig.thumbs.allSatisfy { $0.seq == 1 && $0.width == 320 && $0.height == 200 })
        #expect(rig.thumbs.map(\.image) == [FakeCapturer.image(displayID: 1, bytes: 20_000),
                                            FakeCapturer.image(displayID: 2, bytes: 20_000)])
        #expect(rig.overviewStates.map(\.status) == [.sending, .sending]
                && rig.overviewStates.allSatisfy { $0.totalBytes == 20_000 })
        #expect(capturer.excludedSets.allSatisfy { $0 == [77, 88] })
        #expect(rig.stream.thumbChunks.count == 6, "20 000 bytes is three 8 KiB chunks a display")

        // Paced: never two chunks of a thumbnail less than about an interval apart.
        let interval = Rig.options.overviewChunkIntervalSeconds
        let times = rig.bulkTimes.all
        let gaps = zip(times, times.dropFirst()).map { $1.timeIntervalSince($0) }
        #expect(gaps.count == 5)
        #expect(gaps.allSatisfy { $0 >= interval * 0.5 }, "paced, not a burst: \(gaps)")
        #expect((times.last?.timeIntervalSince(times[0]) ?? 0) >= interval * 5 * 0.7)

        // Independent of 0xDA: the darko stream carried only sound, and the sound went on meanwhile.
        let bulk = Set(rig.stream.bulkSent)
        #expect(!rig.stream.sent.contains { bulk.contains($0) })
        #expect(await rig.until { rig.playback.packets.count > packetsBefore + 3 })
        #expect(made.all == [.desktop(display: 1)])

        // Cancel mid-thumbnail: nothing more of request 2, and no thumbnail of it.
        capturer.imageBytes = 100_000
        #expect(rig.viewer.requestOverview(DarkoOverviewRequest(seq: 2)))
        #expect(await rig.until { chunksOf(2) >= 2 })
        #expect(rig.viewer.cancelOverview(seq: 2))
        #expect(await rig.until { rig.toHost(DarkoOverviewCancel.sub) == 1 })
        await rig.idle(0.3)
        #expect(chunksOf(2) < 26, "13 chunks a display; the cancel cut them short (\(chunksOf(2)))")
        #expect(!rig.thumbs.contains { $0.seq == 2 })

        // A bulk reset mid-thumbnail: that one fails, the next goes whole on the reopened stream.
        #expect(rig.viewer.requestOverview(DarkoOverviewRequest(seq: 3)))
        #expect(await rig.until { chunksOf(3) >= 2 })
        rig.viewer.darkoBulkStreamDidReset()
        rig.stream.resetBulk()
        #expect(await rig.until {
            rig.overviewStates.contains { $0.seq == 3 && $0.status == .failed } && rig.thumbs.contains { $0.seq == 3 }
        })
        #expect(rig.overviewStates.filter { $0.status == .failed }
                == [DarkoOverviewState(seq: 3, displayID: 1, status: .failed)])
        #expect(rig.thumbs.filter { $0.seq == 3 }.map(\.displayID) == [2])
        #expect(rig.thumbs.first { $0.seq == 3 }?.image == FakeCapturer.image(displayID: 2, bytes: 100_000))

        // Locked: refused, nothing captured.
        let capturesBefore = capturer.captureCount
        rig.host.screenLockChanged(true)
        #expect(rig.viewer.requestOverview(DarkoOverviewRequest(seq: 4)))
        #expect(await rig.until { rig.overviewStates.contains { $0.seq == 4 } })
        #expect(rig.overviewStates.last == DarkoOverviewState(seq: 4, displayID: 0, status: .locked))
        #expect(capturer.captureCount == capturesBefore)
        rig.host.screenLockChanged(false)

        // The session's end stops the pacer mid-thumbnail.
        #expect(rig.viewer.requestOverview(DarkoOverviewRequest(seq: 5)))
        #expect(await rig.until { chunksOf(5) > 0 })
        rig.host.sessionEnded()
        await rig.idle(0.05)
        let atEnd = rig.stream.bulkSent.count
        await rig.idle(0.2)
        #expect(rig.stream.bulkSent.count == atEnd, "nothing more after the session ended")
        rig.viewer.detach()
    }

    // MARK: Per-window Aa

    /// `WINDOW_AA_CAPS` after `EXT_HELLO` and on change; `WINDOW_AA_SET` for the shared window through the Host's
    /// resizer (its `minClamped` state, the real scale, the request's seq), `notShared` for another window, `refused`
    /// without a resizer; the stage display is left out of All Screens.
    @Test func m2_windowAa_minClampedAndCaps() async throws {
        let rig = Rig("window-aa")
        let caps = DarkoWindowAaCaps(flags: [.accessibility, .stageAvailable, .stageEnabled], stageDisplayID: 77)
        rig.host.sendWindowAaCaps(caps)
        rig.host.captureTargetChanged(windowID: 42, sharedDisplayID: 1, virtualDisplayID: nil)
        rig.start()
        #expect(await rig.until { rig.viewer.windowAaCaps == caps }, "WINDOW_AA_CAPS follows EXT_HELLO")
        #expect(rig.toViewer(DarkoWindowAaCaps.sub) == 1)
        #expect(rig.host.thumbnailer.excludedDisplayIDs().contains(77), "the stage is not an overview display")

        // No resizer: refused.
        #expect(rig.viewer.setWindowAa(DarkoWindowAaSet(seq: 1, windowID: 42, enabled: true, aaX100: 150,
                                                        paneWidth: 1000, paneHeight: 700)))
        #expect(await rig.until { rig.viewer.windowAaState?.seq == 1 })
        #expect(rig.viewer.windowAaState?.status == .refused)

        // The resizer stops at the app's minimum: larger than asked, the scale actually in effect reported.
        var asked: [DarkoWindowAaSet] = []
        rig.host.onWindowAaSet = { set in
            asked.append(set)
            return DarkoWindowAaState(seq: 0, windowID: set.windowID, status: .applied, flags: [.minClamped],
                                      appliedAaX100: 83, // 1000 points of pane over 1200
                                      actualWidth: 1200, actualHeight: 800)
        }
        let set = DarkoWindowAaSet(seq: 2, windowID: 42, enabled: true, aaX100: 130, paneWidth: 1000, paneHeight: 700)
        #expect(set.aaX100 == 125, "snapped to a detent")
        #expect(rig.viewer.setWindowAa(set))
        #expect(await rig.until { rig.viewer.windowAaState?.seq == 2 }, "the request's seq, whatever the resizer said")
        #expect(asked == [set])
        let state = try #require(rig.viewer.windowAaState)
        #expect(state.status == .applied && state.flags.contains(.minClamped))
        #expect(state.appliedAaX100 == 83 && state.actualWidth == 1200 && state.actualHeight == 800)

        // Another window than the one shared: notShared, the resizer not asked.
        #expect(rig.viewer.setWindowAa(DarkoWindowAaSet(seq: 3, windowID: 99, enabled: true, aaX100: 100,
                                                        paneWidth: 800, paneHeight: 600)))
        #expect(await rig.until { rig.viewer.windowAaState?.seq == 3 })
        #expect(rig.viewer.windowAaState?.status == .notShared && asked.count == 1)

        // The Host's own report, and caps sent only when they change.
        rig.host.sendWindowAaState(DarkoWindowAaState(seq: 0, windowID: 42, status: .off, flags: [.restorePending],
                                                      appliedAaX100: 0, actualWidth: 0, actualHeight: 0))
        #expect(await rig.until { rig.viewer.windowAaState?.flags == [.restorePending] })
        rig.host.sendWindowAaCaps(caps)
        let staged = DarkoWindowAaCaps(flags: [.accessibility, .stageAvailable])
        rig.host.sendWindowAaCaps(staged)
        #expect(await rig.until { rig.viewer.windowAaCaps == staged })
        #expect(rig.toViewer(DarkoWindowAaCaps.sub) == 2)
        rig.end()
    }

    // MARK: Input freshness lease

    /// A 100 ms link with 20 ms of jitter: an age limit of 2·125 + 2·100 + 20 + 50 = 520 ms.
    private static let link: DarkoHostSession.LinkRTTLookup = { (rttUS: 100_000, jitterUS: 20_000) }

    /// End to end through both engines: the gate opens after a lease and a presented surface (the static desktop's
    /// checkpoint), input goes stamped; a 3-second blackout makes the late input expired at the Host, which lets go
    /// of the held button itself, while the Viewer shows "Connection paused" and drops new input (releases still
    /// go); after the link comes back, a fresh lease and a surface resync it; a display switch moves the generation.
    @Test func m2_inputLease_threeSecondBlackout() async throws {
        let rig = Rig("lease", linkRTT: Self.link)
        rig.start()
        #expect(await rig.until { rig.viewer.inputLeaseCounters.leasesReceived == 1 }, "INPUT_LEASE right after EXT_HELLO")
        #expect(!rig.viewer.inputLeaseOpen && !rig.viewer.inputLeasePaused)
        #expect(rig.host.inputLeaseStatus?.maxAgeMs == 520, "from the link's RTT")
        #expect(!rig.send(DarkoInputKind.move, x: 1, y: 1), "closed until resynced")

        // A second lease on an unchanged desktop is the checkpoint: resync, open.
        rig.heartbeat()
        #expect(await rig.until { rig.isOpen })
        #expect(rig.hostLog.lines(with: "resync accepted").count == 1 && rig.viewer.inputLeaseCounters.resyncsSent == 1)
        #expect(rig.toViewer(DarkoInputResyncAck.sub) == 1 && rig.resumedOn.count == 1)

        // Pressed and moved, stamped and admitted.
        #expect(rig.send(DarkoInputKind.buttonDown, x: 10, y: 20, a: 1))
        #expect(rig.send(DarkoInputKind.move, x: 30, y: 40))
        #expect(await rig.until { rig.real.count == 2 })
        #expect(rig.real.map(\.kind) == [Int(DarkoInputKind.buttonDown), Int(DarkoInputKind.move)])
        #expect(rig.host.inputLeaseStatus?.heldButtons == [0])

        // The blackout: a move stamped now arrives 3 s late. The Host refuses it and lets go of the button itself.
        #expect(rig.send(DarkoInputKind.move, x: 50, y: 60))
        rig.clock.advance(ms: 3_000)
        #expect(await rig.until { rig.host.inputDropReasons[.expired] == 1 })
        #expect(rig.real.count == 2, "the late move never reached the Mac")
        #expect(rig.synthetic == [TestInput(kind: 3, x: 30, y: 40, a: 1, b: 0)],
                "button 0 up at the last accepted pointer")
        #expect(rig.host.inputLeaseStatus?.heldButtons == [])

        // The Viewer: "Connection paused" by its own poll, before anyone touches anything.
        #expect(await rig.until { rig.viewer.inputLeasePaused })
        #expect(rig.viewer.inputLeasePauseReason == "Connection paused")
        #expect(rig.pauses.last == .leaseExpired)
        #expect(!rig.send(DarkoInputKind.move, x: 70, y: 70))
        #expect(!rig.send(DarkoInputKind.keyDown))
        #expect(rig.send(DarkoInputKind.buttonUp, x: 70, y: 70, a: 1), "releases still go")
        #expect(await rig.until { rig.host.inputDropReasons[.expired] == 2 },
                "its token aged out too; nothing is let go of twice")
        #expect(rig.synthetic.count == 1)

        // The link is back: a fresh lease, then a presented surface, resync it.
        let leasesBefore = rig.viewer.inputLeaseCounters.leasesReceived
        rig.heartbeat()
        #expect(await rig.until { rig.viewer.inputLeaseCounters.leasesReceived > leasesBefore })
        #expect(rig.viewer.inputLeasePaused, "a lease alone doesn't reopen: the surface must follow it")
        rig.viewer.picturePresented(captureTimestampsUS: [], presentedUS: 0)
        #expect(await rig.until {
            !rig.viewer.inputLeasePaused && rig.hostLog.lines(with: "resync accepted").count == 2
        })
        #expect(rig.viewer.inputLeasePauseReason == nil && rig.viewer.inputLeaseOpen && rig.resumedOn.count == 2)
        #expect(rig.send(DarkoInputKind.move, x: 80, y: 80))
        #expect(await rig.until { rig.real.count == 3 })

        // A display switch: a move stamped before it is stale; the Viewer resyncs on the new generation.
        #expect(rig.send(DarkoInputKind.move, x: 90, y: 90))
        rig.host.invalidateInputGeneration(reason: .displaySwitch)
        #expect(await rig.until { rig.host.inputDropReasons[.staleGeneration] == 1 && rig.viewer.inputLeasePaused })
        #expect(rig.pauses.last == .generationChanged)
        #expect(rig.viewer.inputLeasePauseReason == "Resyncing with the Mac…")
        rig.viewer.picturePresented(captureTimestampsUS: [], presentedUS: 0)
        #expect(await rig.until { rig.isOpen && rig.host.inputLeaseStatus?.generation == 2 })

        // A window switch on the Host moves it again.
        rig.host.captureTargetChanged(windowID: 5, sharedDisplayID: 1, virtualDisplayID: nil)
        #expect(await rig.until { rig.host.inputLeaseStatus?.generation == 3 })
        #expect(rig.synthetic.count == 1, "nothing was held at either switch")
        let counters = rig.viewer.inputLeaseCounters
        #expect(counters.droppedAwaitingFirstLease == 1 && counters.droppedLeaseExpired == 2)
        #expect(rig.toHost(DarkoInputStamp.sub) == 6)
        rig.end()
    }

    /// Every input either side drops counts by its reason, each side's stats fields are this interval's non-zero counts
    /// (nothing: ""), and each dropped click logs one line on the side that dropped it — what the gate knew
    /// (generation, the lease's or token's age) — at most a few a second, the rest counted into the next line's
    /// `suppressed`. Moves are counted, never logged.
    @Test func m2_inputLease_dropsCountByReasonAndClicksLogAsTheyDrop() async throws {
        let rig = Rig("drops")
        rig.start()
        #expect(await rig.until { rig.viewer.inputLeaseCounters.leasesReceived == 1 })
        #expect(rig.viewer.inputDropFields() == "" && rig.host.inputDropFields() == "", "nothing dropped yet")

        // Before the gate first opens: a click and a move, dropped at recognition (`lease_first`); the click logs.
        #expect(!rig.send(DarkoInputKind.buttonDown, x: 1, y: 1, a: 1, b: 1))
        #expect(!rig.send(DarkoInputKind.move, x: 2, y: 2))
        #expect(rig.viewer.inputLeaseCounters.droppedAwaitingFirstLease == 2)
        #expect(rig.viewer.inputDropFields() == "in_drop_lease_first=2")
        #expect(rig.viewer.inputDropFields() == "", "a delta: the next interval's is empty")
        let firstClick = rig.viewerLog.lines(with: "input_drop")
        #expect(firstClick.count == 1)
        #expect(firstClick.first?.hasPrefix("darko: input_drop side=viewer kind=down button=1 reason=lease_first gen=1 "
                                            + "lease_age_ms=0 max_age_ms=350") == true)

        // Open, a click stamped, then a 3 s blackout: the Host refuses it `expired` and logs it with its stamp.
        rig.heartbeat()
        #expect(await rig.until { rig.isOpen })
        #expect(rig.send(DarkoInputKind.buttonDown, x: 10, y: 20, a: 1))
        rig.clock.advance(ms: 3_000)
        #expect(await rig.until { rig.host.inputDropReasons[.expired] == 1 })
        #expect(rig.host.inputDropFields() == "in_drop_expired=1" && rig.host.inputDropFields() == "")
        let hostLine = rig.hostLog.lines(with: "input_drop")
        #expect(hostLine.count == 1)
        let line = hostLine.first ?? ""
        #expect(line.hasPrefix("darko: input_drop side=host kind=down button=0 reason=expired gen=1 stamp_gen=1 token="))
        #expect(line.contains(" token_age_ms=3000 limit_ms=600"), "\(line)")

        // Paused: a flood of clicks writes `linesPerWindow` lines this second; the next second's first line says how
        // many were held back. Every one counts.
        #expect(await rig.until { rig.viewer.inputLeasePaused })
        for i in 0..<10 { #expect(!rig.send(DarkoInputKind.buttonDown, x: i, y: i, a: 1)) }
        let flood = rig.viewerLog.lines(with: "reason=lease_expired")
        #expect(flood.count == InputDropLineLimiter.linesPerWindow)
        #expect(flood.allSatisfy { $0.contains("gen=1 lease_age_ms=") && !$0.contains("suppressed") })
        rig.clock.advance(ms: 1_000)
        #expect(!rig.send(DarkoInputKind.buttonDown, a: 1))
        let afterFlood = rig.viewerLog.lines(with: "reason=lease_expired")
        #expect(afterFlood.count == InputDropLineLimiter.linesPerWindow + 1)
        #expect(afterFlood.last?.hasSuffix(" suppressed=\(10 - InputDropLineLimiter.linesPerWindow)") == true)
        #expect(rig.viewer.inputLeaseCounters.droppedLeaseExpired == 11)
        #expect(rig.viewer.inputDropFields() == "in_drop_lease_expired=11")

        // The app's own shut gate, with no connection attached.
        rig.end()
        rig.viewer.noteAppInputDropped(kind: DarkoInputKind.buttonUp, b: 2)
        rig.viewer.noteAppInputDropped(kind: DarkoInputKind.move, b: 0)
        #expect(rig.viewer.inputDropFields() == "in_drop_gate_closed=2")
        #expect(rig.viewerLog.all.last?.hasPrefix("darko: input_drop side=viewer kind=up button=2 reason=gate_closed")
                == true, "the move the gate dropped logs nothing")
    }

    /// The recovery race: after a blackout the Viewer's first `INPUT_RESYNC` is held up on its way out (the Viewer →
    /// Host direction stalls while leases still arrive) until its token has aged out at the Host. The Viewer stays
    /// closed, with no `onInputLeaseResumed`, the whole time; the Host answers with a new generation's lease and no
    /// `INPUT_RESYNC_ACK`; the Viewer resyncs on generation 2 (the unchanged desktop's checkpoint), reopens on the
    /// correlated ack, and a click 5 ms after `onInputLeaseResumed` is admitted exactly once.
    @Test func m2_inputLease_expiredResyncWaitsForCorrelatedAck() async throws {
        let rig = Rig("resyncAck", linkRTT: Self.link)
        try await rig.startAndOpen()
        #expect(await rig.until { rig.toHost(DarkoInputLeaseAck.sub) == 3 })
        #expect(rig.resumedOn.count == 1 && rig.toViewer(DarkoInputResyncAck.sub) == 1)

        // A 3 s blackout: the Viewer's own poll shows "Connection paused".
        rig.clock.advance(ms: 3_000)
        #expect(await rig.until { rig.viewer.inputLeasePaused })

        // The link comes back toward the Viewer; its way out stays slow.
        rig.holdViewerSends()
        rig.heartbeat()
        #expect(await rig.until { rig.viewer.inputLeaseCounters.leasesReceived == 4 })
        rig.viewer.picturePresented(captureTimestampsUS: [], presentedUS: 0) // INPUT_RESYNC, held up on its way
        #expect(await rig.until { rig.viewer.inputLeaseCounters.resyncsSent == 2 })
        #expect(!rig.viewer.inputLeaseOpen && rig.viewer.inputLeasePaused && rig.resumedOn.count == 1,
                "closed until the Host confirms the resync")
        // The click 5 ms later is dropped right here instead of going out to be refused.
        rig.clock.advance(ms: 5)
        #expect(!rig.send(DarkoInputKind.buttonDown, x: 5, y: 5, a: 1))
        // Fresh leases keep arriving for 875 ms while the resync waits; the Viewer waits with it.
        for i in 1 ... 7 {
            rig.clock.advance(ms: 125)
            rig.heartbeat()
            #expect(await rig.until { rig.viewer.inputLeaseCounters.leasesReceived == 4 + i })
        }
        #expect(!rig.viewer.inputLeaseOpen && rig.viewer.inputLeasePaused && rig.resumedOn.count == 1)
        #expect(rig.viewer.inputLeaseCounters.resyncsSent == 2 && rig.hostLog.lines(with: "resync accepted").count == 1)

        // The way out recovers: the resync reaches the Host 880 ms after its token was issued (admission limit
        // 520 + 250 ms). A new generation and its lease, no ack. One lease of the new generation is no checkpoint;
        // the next finds nothing new to present, so the Viewer resyncs on generation 2 and opens on that resync's ack.
        rig.releaseViewerSends()
        #expect(await rig.until {
            rig.hostLog.lines(with: "resync refused").count == 1 && rig.viewer.inputLeaseCounters.leasesReceived == 12
        })
        #expect(!rig.viewer.inputLeaseOpen && rig.resumedOn.count == 1 && rig.viewer.inputLeaseCounters.resyncsSent == 2)
        rig.heartbeat()
        #expect(await rig.until { rig.resumedOn.count == 2 })
        #expect(rig.hostLog.lines(with: "resync refused").count == 1 && rig.hostLog.lines(with: "resync accepted").count == 2)
        #expect(rig.toViewer(DarkoInputResyncAck.sub) == 2, "no ack for the resync that restarted the generation")
        #expect(rig.viewer.inputLeaseCounters.resyncsSent == 3)
        let status = try #require(rig.resumedOn.last ?? nil)
        #expect(status.generation == 2 && !status.awaitingResync, "reopened only once the Host admits generation 2")

        // A click 5 ms after onInputLeaseResumed: admitted, exactly once.
        rig.clock.advance(ms: 5)
        #expect(rig.send(DarkoInputKind.buttonDown, x: 300, y: 400, a: 1))
        #expect(rig.send(DarkoInputKind.buttonUp, x: 300, y: 400, a: 1))
        #expect(await rig.until { rig.real.count == 2 })
        await rig.idle(0.1)
        #expect(rig.real.map(\.kind) == [Int(DarkoInputKind.buttonDown), Int(DarkoInputKind.buttonUp)])
        #expect(rig.refused == 0 && rig.synthetic.isEmpty)
        rig.end()
    }

    /// The slow reopen: a 3 s blackout during which the Host's heartbeat keeps issuing leases into the stalled stream;
    /// when the link comes back the whole backlog reaches the Viewer in one read. The unchanged desktop's checkpoint
    /// falls due on the backlog's second lease (a token 2.9 s old by then), but the resync goes once the read has been
    /// applied, on its newest token: accepted the first time (no new generation, no second round trip), the gate
    /// reopens on its ack, and the first click is admitted once.
    @Test func m2_inputLease_blackoutBacklogResyncsOnItsNewestToken() async throws {
        let rig = Rig("backlog", linkRTT: Self.link)
        try await rig.startAndOpen()
        #expect(await rig.until { rig.toHost(DarkoInputLeaseAck.sub) == 3 })
        #expect(rig.host.inputLeaseStatus?.admissionLimitMs == 770)

        // The blackout: both directions stall; 24 heartbeats' leases queue on the link.
        rig.holdHostSends()
        rig.holdViewerSends()
        for _ in 1 ... 24 {
            rig.clock.advance(ms: 125)
            rig.heartbeat()
        }
        #expect(await rig.until { rig.viewer.inputLeasePaused })
        #expect(rig.viewer.inputLeaseCounters.leasesReceived == 3)

        // The link is back: the backlog in one read.
        rig.releaseViewerSends()
        rig.releaseHostSends()
        #expect(await rig.until { rig.viewer.inputLeaseOpen })
        #expect(rig.viewer.inputLeaseCounters.leasesReceived == 3 + 24 + 1, "the backlog, then the resync's lease")
        #expect(rig.viewer.inputLeaseCounters.resyncsSent == 2 && rig.toViewer(DarkoInputResyncAck.sub) == 2)
        #expect(rig.hostLog.lines(with: "resync refused").isEmpty)
        let status = try #require(rig.host.inputLeaseStatus)
        #expect(status.generation == 1 && !status.awaitingResync)
        #expect(status.diagnostics.lastResyncTokenAgeUS == 0,
                "the backlog's newest token, issued as the link came back")
        let silenceStart = try #require(status.diagnostics.lastSilenceStartUS)
        #expect(status.diagnostics.lastSilenceEndUS == silenceStart + 3_000_000)
        #expect(rig.hostLog.lines(with: "resync accepted").last
                == "darko: input resync accepted (token 0 ms old, limit 770 ms; after 3000 ms of Viewer silence)")
        let recovery = try #require(rig.viewer.inputLeaseRecovery)
        #expect(recovery.isComplete)
        #expect(recovery.resyncsSent == 1 && recovery.leasesReceived == 25)
        #expect(rig.viewerLog.all.contains { $0.hasPrefix("darko: input recovery ") && $0.contains("×1") })

        // The first click after onInputLeaseResumed: admitted, exactly once.
        rig.clock.advance(ms: 5)
        #expect(rig.send(DarkoInputKind.buttonDown, x: 300, y: 400, a: 1))
        #expect(rig.send(DarkoInputKind.buttonUp, x: 300, y: 400, a: 1))
        #expect(await rig.until { rig.real.count == 2 })
        #expect(rig.refused == 0 && rig.synthetic.isEmpty)
        #expect(rig.hostLog.all.contains("darko: first input after resync admitted (token 5 ms old, limit 770 ms)"))
        rig.end()
    }

    /// A jitter spike on the way out: a click stamped on a lease held 125 ms spends 450 ms getting to the Host (575 ms
    /// old there: past the 520 ms age limit, within the 770 ms admission limit) while the heartbeat's leases keep
    /// reaching the Viewer. Admitted once; no pause, no new generation.
    @Test func m2_inputLease_jitterSpikeClickIsAdmitted() async throws {
        let rig = Rig("jitter", linkRTT: Self.link)
        try await rig.startAndOpen()
        rig.heartbeat() // the lease the click is stamped with
        #expect(await rig.until { rig.viewer.inputLeaseCounters.leasesReceived == 4 })

        rig.clock.advance(ms: 125)
        rig.holdViewerSends()
        #expect(rig.send(DarkoInputKind.buttonDown, x: 10, y: 20, a: 1))
        #expect(rig.send(DarkoInputKind.buttonUp, x: 10, y: 20, a: 1))
        for i in 1 ... 3 {
            rig.clock.advance(ms: 125)
            rig.heartbeat()
            #expect(await rig.until { rig.viewer.inputLeaseCounters.leasesReceived == 4 + i })
        }
        rig.clock.advance(ms: 75)
        rig.releaseViewerSends()
        #expect(await rig.until { rig.real.count == 2 })
        #expect(rig.real.map(\.kind) == [Int(DarkoInputKind.buttonDown), Int(DarkoInputKind.buttonUp)])
        #expect(rig.refused == 0 && rig.synthetic.isEmpty)
        let status = try #require(rig.host.inputLeaseStatus)
        #expect(status.maxAgeMs == 520 && status.admissionLimitMs == 770)
        #expect(status.diagnostics.lastAdmittedTokenAgeUS == 575_000)
        #expect(status.generation == 1 && rig.viewer.inputLeaseOpen && !rig.viewer.inputLeasePaused)
        rig.end()
    }

    /// The held-input blackout: the Viewer holds a drag's mouse-down and Escape when a total blackout silences both
    /// directions for 3 s. On its heartbeat the Host lets go of both itself (mouse-up at the last accepted pointer,
    /// then Escape up) once the Viewer's echoes have been gone for the age limit (520 ms here), not when the link
    /// comes back; the Viewer's own ups, arriving at 3.5 s, are refused; input resumes after a resync.
    @Test func m2_inputLease_heldInputBlackoutWatchdog() async throws {
        let rig = Rig("watchdog", linkRTT: Self.link)
        try await rig.startAndOpen()
        #expect(rig.host.inputLeaseStatus?.maxAgeMs == 520)

        // The drag's mouse-down, a move, and Escape, held.
        #expect(rig.send(DarkoInputKind.buttonDown, x: 10, y: 20, a: 1))
        #expect(rig.send(DarkoInputKind.move, x: 30, y: 40))
        #expect(rig.send(DarkoInputKind.keyDown, x: 53))
        #expect(await rig.until { rig.host.inputLeaseStatus?.heldKeys == [53] })
        #expect(rig.host.inputLeaseStatus?.heldButtons == [0] && rig.real.count == 3)

        // Total blackout: not a packet gets through either way. The Host's heartbeat keeps ticking.
        rig.silence(true)
        var firedAtMs: UInt64?
        for elapsed in stride(from: UInt64(125), through: 3_000, by: 125) {
            rig.clock.advance(ms: 125)
            rig.heartbeat()
            if firedAtMs == nil, !rig.synthetic.isEmpty { firedAtMs = elapsed }
        }
        #expect(firedAtMs == 625, "the first heartbeat past the 520 ms age limit, not when the link comes back")
        #expect(rig.synthetic == [TestInput(kind: 3, x: 30, y: 40, a: 1, b: 0), TestInput(kind: 6, x: 53, y: 0, a: 0, b: 0)],
                "exactly one mouse-up at the last accepted pointer and one Escape up")
        #expect(rig.releaseGenerations == [2, 2], "the generation is invalidated first, then its releases are injected")
        #expect(rig.hostLog.lines(with: "input generation")
                == ["darko: input generation 2 (held input, Viewer silent past 520 ms)"])
        #expect(rig.host.inputLeaseStatus?.generation == 2)
        #expect(rig.host.inputLeaseStatus?.heldButtons == [] && rig.host.inputLeaseStatus?.heldKeys == [])

        // 3.5 s: the link is back and the Viewer's own ups (stamped with its last, old-generation lease) get through.
        rig.clock.advance(ms: 500)
        rig.silence(false)
        #expect(await rig.until { rig.viewer.inputLeasePaused })
        #expect(rig.send(DarkoInputKind.buttonUp, x: 600, y: 600, a: 1), "releases still go")
        #expect(rig.send(DarkoInputKind.keyUp, x: 53))
        #expect(await rig.until { rig.host.inputDropReasons[.staleGeneration] == 2 }, "the late ups are refused")
        #expect(rig.synthetic.count == 2 && rig.real.count == 3, "nothing let go of twice")

        // Generation 2's lease, a surface, the resync and its ack: input flows again.
        rig.heartbeat()
        #expect(await rig.until { rig.viewer.inputLeaseCounters.leasesReceived == 4 })
        rig.viewer.picturePresented(captureTimestampsUS: [], presentedUS: 0)
        #expect(await rig.until { rig.isOpen })
        #expect(rig.host.inputLeaseStatus?.generation == 2)
        #expect(rig.send(DarkoInputKind.buttonDown, x: 1, y: 2, a: 1))
        #expect(await rig.until { rig.host.inputLeaseStatus?.heldButtons == [0] })
        #expect(rig.real.count == 4)
        rig.end()
    }

    @Test(arguments: [false, true], [false, true])
    func inputLeasePauseNeedsBothPeers(hostSupportsPause: Bool, viewerSupportsPause: Bool) async throws {
        var options = Rig.options
        options.features = hostSupportsPause ? .all.union(.pausesInputLease) : .all
        let features: DarkoFeatures = viewerSupportsPause ? .all.union(.pausesInputLease) : .all
        let rig = Rig("lease-pause", options: options, viewerFeatures: features)
        defer { rig.end() }
        try await rig.startAndOpen()
        #expect(rig.send(DarkoInputKind.buttonDown, x: 12, y: 34, a: 1))
        try #require(await rig.until { rig.host.inputLeaseStatus?.heldButtons == [0] })
        let generation = try #require(rig.host.inputLeaseStatus?.generation)
        let leases = rig.toViewer(DarkoInputLease.sub)

        rig.viewer.setInputLeaseSuspended(true)
        rig.onQueue { $0.viewer.setContentPaused(true) }
        try #require(await rig.until { rig.onQueue { $0.host.contentPaused } })
        rig.heartbeat()
        rig.runQueueOnly(ms: 20)

        if hostSupportsPause && viewerSupportsPause {
            #expect(rig.toViewer(DarkoInputLease.sub) == leases)
            #expect(rig.releaseGenerations == [generation &+ 1])
            #expect(!rig.viewer.inputLeaseOpen)
            rig.viewer.setInputLeaseSuspended(false)
            rig.onQueue { $0.viewer.setContentPaused(false) }
            try #require(await rig.until { rig.toViewer(DarkoInputLease.sub) == leases + 1 })
            #expect(!rig.isOpen)
            rig.viewer.picturePresented(captureTimestampsUS: [], presentedUS: 0)
            #expect(await rig.until { rig.isOpen })
            #expect(rig.send(DarkoInputKind.buttonDown, x: 56, y: 78, a: 1))
            #expect(await rig.until { rig.real.count == 2 })
        } else {
            #expect(rig.toViewer(DarkoInputLease.sub) == leases + 1)
            #expect(rig.host.inputLeaseStatus?.generation == generation)
            #expect(rig.isOpen && rig.synthetic.isEmpty)
        }
    }

    /// A healthy, unchanged desktop: the Viewer holds a drag and ⇧ for six seconds with no picture and no input,
    /// only the heartbeat's leases and their `INPUT_LEASE_ACK` echoes. Nothing is let go of; the real ups end it.
    @Test func m2_inputLease_staticDesktopHeldInputStaysHeld() async throws {
        let rig = Rig("echo", linkRTT: Self.link)
        try await rig.startAndOpen()
        #expect(rig.send(DarkoInputKind.buttonDown, x: 10, y: 20, a: 1))
        #expect(rig.send(DarkoInputKind.keyDown, x: 56))
        #expect(await rig.until { rig.host.inputLeaseStatus?.heldKeys == [56] })

        for i in 1 ... 48 { // six seconds of 125 ms heartbeats
            rig.clock.advance(ms: 125)
            rig.heartbeat()
            try #require(await rig.until { rig.host.inputLeaseStatus?.lastViewerEchoUS == rig.clock.nowUS },
                         "a valid echo for heartbeat \(i)")
        }
        #expect(rig.synthetic.isEmpty)
        #expect(rig.host.inputLeaseStatus?.heldButtons == [0] && rig.host.inputLeaseStatus?.heldKeys == [56])
        #expect(rig.host.inputLeaseStatus?.generation == 1)
        #expect(rig.viewer.inputLeaseOpen && !rig.viewer.inputLeasePaused)

        #expect(rig.send(DarkoInputKind.buttonUp, x: 10, y: 20, a: 1))
        #expect(rig.send(DarkoInputKind.keyUp, x: 56))
        #expect(await rig.until { rig.host.inputLeaseStatus?.heldKeys == [] })
        #expect(rig.host.inputLeaseStatus?.heldButtons == [])
        #expect(rig.real.map(\.kind) == [2, 5, 3, 6] && rig.synthetic.isEmpty)
        rig.end()
    }

    /// Agent input (`0x80`) passes both gates untouched, stamp or no stamp, open gate or not; an unstamped person's
    /// input is refused.
    @Test func m2_inputLease_agentBypass() async {
        let rig = Rig("agent")
        rig.start()
        #expect(await rig.until { rig.viewer.inputLeaseCounters.leasesReceived == 1 })
        #expect(!rig.viewer.inputLeaseOpen)
        let agentMove = DarkoInputKind.move | DarkoInputKind.agentFlag
        #expect(rig.send(agentMove, x: 5, y: 6), "agent input is never dropped")
        #expect(await rig.until { rig.real.map(\.kind) == [Int(agentMove)] })
        #expect(rig.toHost(DarkoInputStamp.sub) == 0, "nor stamped")

        // A person's input without a stamp (straight onto the engine): refused, nothing injected.
        rig.onQueue { _ = $0.viewer.sendInput(kind: DarkoInputKind.move, x: 1, y: 2, a: 0, b: 0) }
        #expect(await rig.until { rig.host.inputDropReasons[.missingStamp] == 1 })
        #expect(rig.real.count == 1)
        rig.end()
    }

    /// The encode stall: a click whose token was 250 ms old when the Host's transport took it in, handled 400 ms
    /// later behind a slow encode tick (650 ms after issue, past the 600 ms admission limit), is judged at its
    /// arrival and admitted. The same click judged when the engine queue gets to it (a clock the engine's arrivals
    /// aren't on) is refused as expired.
    @Test func m2_inputLease_arrivalOutlivesEncodeStall() async throws {
        for judgedAtArrival in [true, false] {
            let rig = Rig("stall-\(judgedAtArrival)", arrivalsOnClock: judgedAtArrival)
            try await rig.startAndOpen()
            #expect(rig.host.inputLeaseStatus?.admissionLimitMs == 600)

            // A fresh lease; the click goes 5 ms after it and reaches the Host's transport 250 ms after its issue.
            let leasesBefore = rig.viewer.inputLeaseCounters.leasesReceived
            rig.heartbeat()
            #expect(await rig.until { rig.viewer.inputLeaseCounters.leasesReceived > leasesBefore })
            rig.holdViewerSends()
            rig.clock.advance(ms: 5)
            #expect(rig.send(DarkoInputKind.buttonDown, x: 10, y: 20, a: 1))
            await rig.idle(0.05)   // on the link, held at the Host's end
            #expect(rig.real.count + rig.refused == 0)
            rig.clock.advance(ms: 245)
            let arrivedUS = rig.clock.nowUS
            // The engine queue gets to it after a 400 ms encode tick.
            rig.clock.advance(ms: 400)
            rig.releaseViewerSends(arrivedUS: arrivedUS)
            #expect(await rig.until { rig.real.count + rig.refused == 1 })
            if judgedAtArrival {
                #expect(rig.real.map(\.kind) == [Int(DarkoInputKind.buttonDown)], "admitted at its arrival")
                #expect(rig.host.inputLeaseStatus?.diagnostics.lastAdmittedTokenAgeUS == 250_000)
                #expect(rig.host.inputLeaseStatus?.heldButtons == [0])
            } else {
                #expect(rig.host.inputDropReasons == [.expired: 1], "judged 650 ms after issue: expired")
            }
            rig.end()
        }
    }

    /// The heartbeat runs on its own queue: while a 400 ms encode tick holds the engine queue, leases keep going
    /// straight to the control stream, issued and sent in order.
    @Test func m2_inputLease_heartbeatOutlivesEncodeStall() async throws {
        let sends = Log<Data>()
        /// The `INPUT_LEASE`s that went straight to the control stream, in order.
        func leases() -> [DarkoInputLease] {
            var deframer = ControlDeframer()
            for data in sends.all { deframer.append(data) }
            var out: [DarkoInputLease] = []
            while let event = deframer.next() {
                if case .message(.darkoExtension(let sub, let body)) = event,
                   case .inputLease(let lease)? = DarkoExtMessage.decode(sub: sub, payload: body[...]) { out.append(lease) }
            }
            return out
        }
        var options = Rig.options
        options.inputLeaseAutoHeartbeat = true
        let rig = Rig("leaseQueue", options: options, sendControl: { sends.append($0) })
        rig.start()
        #expect(await rig.until { leases().count >= 2 },
                "straight to the control stream once the engine is past its HELLO")
        let before = leases().count
        rig.queue.async { Thread.sleep(forTimeInterval: 0.4) }   // a slow encode tick
        try await Task.sleep(for: .milliseconds(390))
        let during = leases().count - before
        #expect(during >= 2, "heartbeats went on during the stall (\(during))")
        let sent = leases()
        #expect(zip(sent, sent.dropFirst()).allSatisfy { $0.token < $1.token && $0.generation == $1.generation },
                "in the order issued")
        rig.end()
    }

    /// The lease queue's own watchdog: with the Viewer silent, a held button is let go of on the engine queue, once.
    @Test(arguments: [false, true])
    func m2_inputLease_theLeaseQueueFindsHeldInputOverdue(releasedMeanwhile: Bool) async throws {
        var options = Rig.options
        options.inputLeaseAutoHeartbeat = true
        let sent = Log<Data>()
        let rig = Rig("leaseQueueWatchdog\(releasedMeanwhile)", options: options, arrivalsOnClock: true,
                      sendControl: { sent.append($0) })
        try await rig.startAndOpen()
        #expect(rig.send(DarkoInputKind.buttonDown, x: 10, y: 20, a: 1))
        #expect(await rig.until { rig.host.inputLeaseStatus?.heldButtons == [0] })
        rig.silence(true)

        // An echo got to the transport before the deadline, but still waits behind an encode tick.
        try #require(await rig.until { !sent.all.isEmpty })
        var deframer = ControlDeframer()
        deframer.append(try #require(sent.all.last))
        guard case let .message(.darkoExtension(sub, body))? = deframer.next(),
              case let .inputLease(lease)? = DarkoExtMessage.decode(sub: sub, payload: body[...]) else {
            Issue.record("The lease heartbeat sent no lease")
            return
        }
        let echo = DarkoExtMessage.inputLeaseAck(DarkoInputLeaseAck(echoing: lease))
        let bytes = Data(ControlMessage.darkoExtension(sub: echo.sub, body: echo.encodePayload()).encoded())
        let engine = rig.onQueue { $0.host }, clock = rig.clock
        let limit = UInt64(try #require(rig.host.inputLeaseStatus?.heldInputMaxAgeMs))
        let arrivedUS = clock.nowUS + limit * 500
        let finishTick = DispatchSemaphore(value: 0)
        rig.queue.async {
            _ = finishTick.wait(timeout: .now() + 3)
            engine.handleControl(bytes, nowUS: arrivedUS)
        }
        clock.advance(ms: limit + 10)
        let firstLook = sent.all.count + 2
        let deadline = ContinuousClock.now + .seconds(2)
        while sent.all.count < firstLook, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        if releasedMeanwhile {
            // The person lets go on the Host's input queue, which doesn't wait for the tick: refused, and never said again.
            #expect(engine.onFilterInputAt?(DarkoInputKind.buttonUp, 10, 20, 1, 0, clock.nowUS) == false)
            finishTick.signal()
            #expect(await rig.until { rig.synthetic == [TestInput(kind: 3, x: 10, y: 20, a: 1, b: 0)] },
                    "the echo doesn't leave the button down")
            #expect(rig.host.inputLeaseStatus?.heldButtons == [])
            return rig.end()
        }
        finishTick.signal()
        #expect(sent.all.count >= firstLook, "the lease queue looked while the echo waited")
        await rig.idle(0.25)
        #expect(rig.synthetic.isEmpty && rig.host.inputLeaseStatus?.heldButtons == [0])

        // With no echo in flight this time, the same latch releases the button, once.
        rig.clock.advance(ms: 1_000)
        #expect(await rig.until { !rig.synthetic.isEmpty })
        await rig.idle(0.4)
        #expect(rig.synthetic == [TestInput(kind: 3, x: 10, y: 20, a: 1, b: 0)])
        #expect(rig.releaseGenerations == [2] && rig.host.inputLeaseStatus?.generation == 2)
        rig.end()
    }

    /// A static desktop's checkpoint (a second lease with nothing pending to present) stands for a picture only once
    /// the grid has shown one: before its first picture the gate stays closed however many leases come. A new
    /// generation while closed starts the count again: one lease of it is no checkpoint, the next is.
    @Test func m2_inputLease_checkpointNeedsTheGridsPictureAndTheGeneration() async throws {
        let rig = Rig("checkpoint")
        rig.start(pictureShown: false)
        #expect(await rig.until { rig.viewer.inputLeaseCounters.leasesReceived == 1 })
        for i in 2 ... 4 {
            rig.heartbeat()
            #expect(await rig.until { rig.viewer.inputLeaseCounters.leasesReceived == i })
        }
        await rig.idle(0.1)
        #expect(!rig.viewer.inputLeaseOpen && rig.viewer.inputLeaseCounters.resyncsSent == 0,
                "no picture of this grid yet: three leases are no checkpoint")
        rig.viewer.pictureReady()
        #expect(await rig.until { rig.isOpen })
        #expect(rig.viewer.inputLeaseCounters.resyncsSent == 1)

        // Closed by a blackout; one lease of generation 1 comes back, then a display switch's generation 2.
        rig.clock.advance(ms: 3_000)
        #expect(await rig.until { rig.viewer.inputLeasePaused })
        let received = rig.viewer.inputLeaseCounters.leasesReceived
        rig.heartbeat()
        #expect(await rig.until { rig.viewer.inputLeaseCounters.leasesReceived == received + 1 })
        rig.host.invalidateInputGeneration(reason: .displaySwitch)
        #expect(await rig.until {
            rig.viewer.inputLeaseCounters.leasesReceived == received + 2 && rig.host.inputLeaseStatus?.generation == 2
        })
        await rig.idle(0.1)
        #expect(!rig.viewer.inputLeaseOpen && rig.viewer.inputLeaseCounters.resyncsSent == 1,
                "one lease of the new generation is no checkpoint")
        rig.heartbeat()
        #expect(await rig.until { rig.isOpen && rig.host.inputLeaseStatus?.generation == 2 })
        #expect(rig.viewer.inputLeaseCounters.resyncsSent == 2)
        rig.end()
    }

    /// What Glass Act runs for a display switch, an auto-scale rung or a RESIZE while the session stays up:
    /// `configure` again for the same connection (`reconfigureEngineInSession`). By then the Host's input mapping is
    /// already the new picture's, so the drag is let go of at its pointer carried into the new picture's pixels, never
    /// at the old picture's coordinates.
    @Test func fable_inputLease_inSessionRebuildReleasesAtTheRemappedPointer() async throws {
        let rig = Rig("rebuild")
        try await rig.startAndOpen()

        // A drag under way near the right edge of the 256 × 256 picture.
        #expect(rig.send(DarkoInputKind.buttonDown, x: 250, y: 100, a: 1))
        #expect(rig.send(DarkoInputKind.move, x: 255, y: 100))
        try #require(await rig.until { rig.host.inputLeaseStatus?.heldButtons == [0] && rig.real.count == 2 })

        // The rebuild: a 512 × 512 engine (the capture scaled back to native) on the same connection.
        rig.rebuild(width: 512, height: 512)
        // (255, 100) of 256 × 256 is (510, 200) of 512 × 512: where the press is on the Mac.
        #expect(rig.synthetic == [TestInput(kind: 3, x: 510, y: 200, a: 1, b: 0)])
        #expect(rig.releaseGenerations == [2], "the generation is invalidated first, then its releases are injected")
        #expect(rig.host.inputLeaseStatus?.heldButtons.isEmpty == true)
        #expect(rig.host.inputLeaseStatus?.awaitingResync == true, "a new generation")
        rig.end()
    }

    /// A rebuild still queued on the engine queue when its session ends: the dead transport is never taken up again.
    @Test func aConfigureAfterItsSessionEndedDoesNothing() async {
        let rig = Rig("ended")
        rig.end()
        let engine = rig.onQueue { [host = rig.host, stream = rig.stream] pair in
            let rebuilt = HostEngine(width: 128, height: 128, transport: pair.link.a)
            host.configure(engine: rebuilt, darkoStream: stream) { _ in }
            return rebuilt.extraHelloCaps == 0 && rebuilt.onDarkoExtensionAt == nil && rebuilt.onFilterInputAt == nil
        }
        await rig.idle(0.1)
        #expect(engine, "left as the Host made it")
        #expect(rig.hostLog.all == ["darko: session began (viewer)", "darko: session ended"])
    }

    // MARK: Sound, path and RTT

    /// `setAppLocked` reaches the sound's output at once, before any packet, and again at the next attach while
    /// locked; opened, it goes at once too.
    @Test func m2_appLock_forwardsToPlaybackAtOnce() async {
        let rig = Rig("appLock")
        #expect(!rig.viewer.appLocked)
        rig.viewer.setAppLocked(true)
        #expect(rig.viewer.appLocked && rig.playback.events.last == .appLocked(true))
        rig.viewer.detach()
        rig.viewer.attach(engine: rig.pair.viewer, queue: rig.queue)
        #expect(Array(rig.playback.events.suffix(3)) == [.started(away: false), .muted(false), .appLocked(true)],
                "a new connection's output is told again")
        rig.viewer.setAppLocked(false)
        #expect(!rig.viewer.appLocked && rig.playback.events.last == .appLocked(false))
        rig.end()
    }

    /// The path's away and the scene's foreground are separate settings of the sound's output; the display's refresh
    /// and the link's round trip reach it.
    @Test func m2_audio_awayVersusSceneActive_andRTT() async {
        let queue = DispatchQueue(label: "test.engine.away")
        let playback = RecordingPlayback()
        let viewer = DarkoViewerSession(fidelityMode: .hybridAuto, audioEnabled: true, playback: playback)
        let pair = queue.sync { DarkoPair(queue: queue, width: 128, height: 128, video: false) }
        viewer.attach(engine: pair.viewer, queue: queue, away: true)
        #expect(playback.events.first == .started(away: true) && viewer.isAway)
        func newEvents(_ body: () -> Void) -> [RecordingPlayback.Event] {
            let before = playback.events.count
            body()
            return Array(playback.events.dropFirst(before))
        }
        #expect(newEvents { viewer.setSceneActive(false) } == [.foreground(false)], "background is not away")
        #expect(viewer.isAway)
        #expect(newEvents { viewer.setSceneActive(true) } == [.foreground(true)])
        #expect(newEvents { viewer.setAway(false) } == [.away(false)], "the path, not the scene")
        #expect(newEvents { viewer.setAway(false) }.isEmpty)
        #expect(newEvents { viewer.setAway(true) } == [.away(true)])
        #expect(newEvents { viewer.setDisplayRefresh(120) } == [.refresh(1.0 / 120)])
        #expect(newEvents { viewer.setDisplayRefresh(0) }.isEmpty)
        #expect(newEvents { viewer.updateTransportRTT(12_400) } == [.rtt(12)])
        #expect(newEvents { viewer.updateTransportRTT(nil) } == [.rtt(nil)])

        viewer.detach()
        #expect(playback.events.last == .ended)
        #expect(newEvents { viewer.attach(engine: pair.viewer, queue: queue) }.first == .started(away: false))
        viewer.detach()
    }

    /// Headphones out: the output mutes itself, and the session's mute says so, on this connection and the next.
    @Test func m2_audio_routeMute() async {
        let queue = DispatchQueue(label: "test.engine.route-mute")
        let playback = RecordingPlayback()
        let viewer = DarkoViewerSession(fidelityMode: .hybridAuto, audioEnabled: true, playback: playback)
        let pair = queue.sync { DarkoPair(queue: queue, width: 128, height: 128, video: false) }
        viewer.attach(engine: pair.viewer, queue: queue)
        #expect(!viewer.audioMuted && playback.events.last == .muted(false))
        playback.onRouteMuted?()
        #expect(viewer.audioMuted, "the UI shows the mute, and one tap unmutes")
        viewer.detach()
        viewer.attach(engine: pair.viewer, queue: queue)
        #expect(playback.events.last == .muted(true), "a reconnect stays muted")
        viewer.audioMuted = false
        #expect(playback.events.last == .muted(false))
        viewer.detach()
    }

    /// `AUDIO_PACKETS` is shed past the backlog cap, `AUDIO_FORMAT` never; no sound of the shared content while
    /// the Host waits for a window to be picked; the handshake's `AUDIO_SET` waits for the first capture target, so
    /// one source starts, not two.
    @Test func m2_audio_backlogWindowPickAndSingleStart() async {
        // The backlog.
        let stream = TestDarkoStream()
        let sender = AudioStreamSender(stream: stream)
        stream.backlogFull = true
        sender.send(Data([AudioStreamMessage.typeFormat, 0]))
        sender.send(Data([AudioStreamMessage.typePackets, 0]))
        #expect(stream.sent == [Data([AudioStreamMessage.typeFormat, 0])], "the format goes whatever the backlog")
        #expect(stream.dropped == 1)
        stream.backlogFull = false
        sender.send(Data([AudioStreamMessage.typePackets, 1]))
        #expect(stream.sent.count == 2)

        // A window not picked yet.
        let waiting = AudioSourcePolicy.decide(AudioSourceInputs(enabled: true, sharedDisplayID: 1,
                                                                 awaitingWindowSelection: true))
        #expect(waiting.key == nil && waiting.status == .off)
        #expect(waiting.reason == AudioSourcePolicy.awaitingWindowSelectionReason)
        let wholeMac = AudioSourcePolicy.decide(AudioSourceInputs(enabled: true, requestSource: .wholeMac,
                                                                  sharedDisplayID: 1, awaitingWindowSelection: true))
        #expect(wholeMac.key == .desktop(display: 1), "the whole Mac doesn't wait for a window")

        // One source at the session's start, for the target that settled.
        var options = Rig.options
        options.captureTargetDebounceSeconds = 0.6
        let made = Log<AudioKey>()
        let rig = Rig("single-start", options: options, audio: true, makeAudioSource: { key, _, queue in
            made.append(key)
            return .source(ToneSource(queue: queue), line: "Audio: a stand-in (test).")
        })
        rig.start()
        await rig.idle(0.05)   // the handshake's AUDIO_SET reaches the Host's main actor first
        #expect(rig.host.viewerSpeaksDarko && made.all.isEmpty, "no source before the first target")
        rig.host.captureTargetChanged(windowID: 0, sharedDisplayID: 7, virtualDisplayID: nil)
        #expect(await rig.until { !made.all.isEmpty })
        await rig.idle(0.5)
        #expect(made.all == [.desktop(display: 7)], "one SCStream, for the settled target")
        rig.end()
    }

    /// On a relayed path, Hybrid and Compressed are capped at the relay ceiling (each cap the stricter), Strict
    /// never; the cap follows the path live.
    @Test func m2_relayedPath_bitrateCeiling() async {
        let ceiling = DarkoHostSession.Options().relayedCeiling
        #expect(ceiling == CompressedParams.default)
        let hybrid = DarkoFidelitySet(mode: .hybridAuto)
        let relayedHybrid = DarkoHostSession.knobs(for: hybrid, relayed: true, ceiling: ceiling)
        #expect(relayedHybrid.encoderCeilingKbps == 3500 && relayedHybrid.tileCapKbps == 1500)
        let directHybrid = DarkoHostSession.knobs(for: hybrid, relayed: false, ceiling: ceiling)
        #expect(directHybrid.encoderCeilingKbps == nil && directHybrid.tileCapKbps == nil)
        #expect(DarkoHostSession.knobs(for: hybrid, relayed: true, ceiling: nil).encoderCeilingKbps == nil)
        let strict = DarkoHostSession.knobs(for: DarkoFidelitySet(mode: .strictLossless), relayed: true,
                                            ceiling: ceiling)
        #expect(strict.encoderCeilingKbps == nil && strict.tileCapKbps == nil, "exact pixels are never capped")
        let compressed = DarkoFidelitySet(mode: .compressed,
                                          params: CompressedParams(maxVideoKbps: 2000, maxTileKbps: 4000,
                                                                   captureScalePct: 100, holdVideo: true))
        let relayedCompressed = DarkoHostSession.knobs(for: compressed, relayed: true, ceiling: ceiling)
        #expect(relayedCompressed.encoderCeilingKbps == 2000 && relayedCompressed.tileCapKbps == 1500)

        // Live: relayed at the start, then direct, then relayed again in Strict.
        let relayed = PacketPathInfo(kind: .ice, route: .relayed, relayProtocol: .udp, isRemotePath: true)
        let rig = Rig("relay", path: relayed)
        rig.start()
        #expect(await rig.until { rig.host.viewerSpeaksDarko })
        #expect(rig.host.isRelayedPath)
        #expect(rig.host.knobs.encoderCeilingKbps == 3500)
        #expect(rig.onQueue { $0.host.rateLimit } == .capped(bytesPerSecond: 1500 * 125))
        #expect(rig.onQueue { $0.host.videoBitrateCeiling } == 3_500_000)
        rig.stream.pathInfo = .directUDP
        #expect(await rig.until { !rig.host.isRelayedPath })
        #expect(rig.host.knobs.encoderCeilingKbps == nil && rig.onQueue { $0.host.videoBitrateCeiling } == nil)
        #expect(rig.onQueue { $0.host.rateLimit } == rig.initialRateLimit)
        #expect(rig.hostLog.lines(with: "packet path") == ["darko: packet path direct: relay ceiling off"])
        rig.viewer.fidelityMode = .strictLossless
        #expect(await rig.until { rig.host.fidelity.mode == .strictLossless })
        rig.stream.pathInfo = relayed
        #expect(await rig.until { rig.host.isRelayedPath })
        #expect(rig.host.knobs.encoderCeilingKbps == nil && rig.host.knobs.tileCapKbps == nil)
        #expect(rig.onQueue { $0.host.rateLimit } == rig.initialRateLimit)
        rig.end()
    }
}

/// The Mac's lock screen and keyboard as `HostUnlockService` sees them, on a virtual clock (main).
@MainActor
private final class FakeMac {
    var screen = UnlockLockScreen(locked: false, displayAwake: true, fieldReady: true)
    var clock: TimeInterval = 1_000
    var correctPassword: [UInt8] = []
    /// The Host's "Allow Darko Devices to Unlock This Mac" setting.
    var settingEnabled = true
    /// While set, each of the service's waits waits on it first (the test acts meanwhile).
    var holdWaits: Gate?
    /// What was typed, as text (the test's own copy).
    var typed: [String] = []
    /// A slow lock screen: the right password unlocks the Mac this long after it is typed (virtual clock).
    var unlockDelay: TimeInterval?
    private var unlockAt: TimeInterval?
    private let suite = "darko.tests.unlock.\(UUID().uuidString)"

    deinit { UserDefaults.standard.removePersistentDomain(forName: suite) }

    private func type(password: [UInt8]) {
        typed.append(String(decoding: password, as: UTF8.self))
        guard !correctPassword.isEmpty, password == correctPassword else { return }
        if let unlockDelay { unlockAt = clock + unlockDelay } else { screen.locked = false }
    }

    /// The lock screen now (a slow unlock lands once its time has come).
    func read() -> UnlockLockScreen {
        if let at = unlockAt, clock >= at {
            screen.locked = false
            unlockAt = nil
        }
        return screen
    }

    func makeService() -> HostUnlockService {
        HostUnlockService(environment: HostUnlockService.Environment(
            probe: { [unowned self] in self.read() },
            settingEnabled: { [unowned self] in self.settingEnabled },
            accessibilityTrusted: { true },
            typer: { [unowned self] in self.type(password: $0) },
            wakeDisplay: {},
            clock: { [unowned self] in self.clock },
            sleep: { [unowned self] seconds in
                if let hold = self.holdWaits { await hold.wait() }
                self.clock += seconds
                await Task.yield()
            },
            defaults: UserDefaults(suiteName: suite)!))
    }
}
