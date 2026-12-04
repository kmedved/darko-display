import Foundation
import Testing
import os
import CoreGraphics
import GlassActWire
import GlassActCore
import GlassActTransport
import GlassActSession
import DarkoCore
import DuoDerived
import DarkoAudioWire
import DarkoAudioHost
import DarkoHostEngine
import DarkoViewerEngine

// M2: feature negotiation, Auto-Unlock, All Screens on the bulk stream, per-window Aa, the input freshness lease, and
// the Carbon / Astra audio and path fixes. In the same serialized suite as M1 (no two pairs at once).
extension DarkoEngineTests {
    // MARK: M2.1 Negotiation

    /// `EXT_HELLO` both ways: what is in force is what both sides offer, for each of the six M2 bits missing on
    /// either side (M3's two: `m3_extHello_menuBarAndCurtainBits`); a feature not in force sends nothing of its own
    /// and its Viewer calls refuse.
    @Test func m2_extHello_intersectsEveryFeatureBit() async throws {
        let bits: [DarkoFeatures] = [.fidelity, .audio, .autoUnlock, .overview, .windowAa, .inputLease]
        #expect(bits.reduce(DarkoFeatures()) { $0.union($1) } == DarkoFeatures(rawValue: 0x3F))
        #expect(DarkoFeatures.all.rawValue == 0xFF)
        for bit in bits {
            for hostLacks in [true, false] {
                var options = M2Rig.options
                options.features = hostLacks ? DarkoFeatures.all.subtracting(bit) : .all
                let viewerFeatures: DarkoFeatures = hostLacks ? .all : DarkoFeatures.all.subtracting(bit)
                let want = DarkoFeatures.all.subtracting(bit)
                let label = "bit \(bit.rawValue) missing on the \(hostLacks ? "Host" : "Viewer")"
                let rig = M2Rig("hello", options: options, viewerFeatures: viewerFeatures)
                rig.host.sendWindowAaCaps(DarkoWindowAaCaps(flags: [.accessibility]))
                rig.start()
                let agreed = await waitUntil(rig.pair) {
                    rig.viewer.activeFeatures == want && rig.host.activeFeatures == want
                }
                #expect(agreed, "\(label)")
                #expect(rig.viewer.hostFeatures == options.features, "\(label)")
                #expect(rig.host.viewerHello?.features == viewerFeatures, "\(label)")
                await rig.idle(0.1)
                let subs = rig.subsToViewer
                #expect(subs.contains(DarkoWire.Sub.inputLease) == want.contains(.inputLease), "\(label)")
                #expect(subs.contains(DarkoWire.Sub.lockState) == want.contains(.autoUnlock), "\(label)")
                #expect(subs.contains(DarkoWire.Sub.windowAaCaps) == want.contains(.windowAa), "\(label)")
                #expect((rig.viewer.lockState != nil) == want.contains(.autoUnlock), "\(label)")
                #expect((rig.viewer.windowAaCaps != nil) == want.contains(.windowAa), "\(label)")
                // Without the lease nothing is gated; with it, nothing goes until a lease and a presented surface.
                #expect(rig.viewer.inputLeaseOpen == !want.contains(.inputLease), "\(label)")
                #expect(isDrop(rig.viewer.prepareInput(kind: DarkoInputKind.move)) == want.contains(.inputLease),
                        "\(label)")
                if !want.contains(.autoUnlock) {
                    let request = try #require(DarkoUnlockRequest(requestID: 1, epoch: 0, password: Array("pw".utf8)))
                    #expect(!rig.viewer.sendUnlock(request), "\(label)")
                }
                if !want.contains(.overview) {
                    #expect(!rig.viewer.requestOverview(DarkoOverviewRequest(seq: 1)), "\(label)")
                    #expect(!rig.viewer.cancelOverview(), "\(label)")
                }
                if !want.contains(.windowAa) {
                    #expect(!rig.viewer.setWindowAa(DarkoWindowAaSet(seq: 1, windowID: 1, enabled: true, aaX100: 100,
                                                                     paneWidth: 100, paneHeight: 100)), "\(label)")
                }
                rig.end()
            }
        }
    }

    // MARK: M2.2 Auto-Unlock

    /// `LOCK_STATE` after `EXT_HELLO`, at each lock change and on the poll while locked; `UNLOCK_REQUEST` typed
    /// once the field is ready (`typed`, then `unlocked` or `wrongPassword`), refused without typing otherwise; a
    /// malformed `0x21` dropped on either side without its length in any log, and the password never logged.
    @Test func m2_autoUnlock_flowsAndRedaction() async throws {
        let mac = FakeMac()
        let suite = "darko.tests.unlock.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let rig = M2Rig("unlock")
        let service = HostUnlockService(environment: mac.environment(defaults: defaults))
        rig.host.unlockService = service
        var results: [DarkoUnlockResult] = []
        var lockStates: [DarkoLockState] = []
        rig.viewer.onUnlockResult = { results.append($0) }
        rig.viewer.onLockState = { lockStates.append($0) }
        rig.start()

        // After EXT_HELLO: unlocked.
        let first = await waitUntil(rig.pair) { rig.viewer.lockState != nil }
        #expect(first, "LOCK_STATE follows EXT_HELLO")
        #expect(rig.viewer.lockState?.state == .unlocked)
        #expect(rig.viewer.lockState?.epoch == 0)

        // Locked, the field not ready yet; then ready, which only the poll can see.
        mac.screen = UnlockLockScreen(locked: true, displayAwake: true, fieldReady: false)
        rig.host.screenLockChanged(true)
        let locked = await waitUntil(rig.pair) { rig.viewer.lockState?.state == .locked }
        #expect(locked)
        #expect(rig.viewer.lockState?.epoch == 1 && rig.viewer.lockState?.canUnlock == true)
        mac.screen.fieldReady = true
        let ready = await waitUntil(rig.pair) { rig.viewer.lockState?.state == .lockedReady }
        #expect(ready, "the 0.5 s poll while locked reports the field ready")
        let sentWhileSteady = rig.host.counters.lockStatesSent
        await rig.idle(0.25)
        #expect(rig.host.counters.lockStatesSent == sentWhileSteady, "the poll sends changes only")

        // The right password: typed once the field has held, then unlocked.
        mac.correctPassword = Array("correct horse".utf8)
        #expect(rig.viewer.sendUnlock(try #require(DarkoUnlockRequest(requestID: 1, epoch: 1,
                                                                      password: Array("correct horse".utf8)))))
        let unlocked = await waitUntil(rig.pair) { results.count == 2 }
        #expect(unlocked)
        #expect(results.map(\.result) == [.typed, .unlocked])
        #expect(results.allSatisfy { $0.requestID == 1 && $0.epoch == 1 })
        #expect(mac.typed == ["correct horse"])
        rig.host.screenLockChanged(false)
        let afterUnlock = await waitUntil(rig.pair) { rig.viewer.lockState?.state == .unlocked }
        #expect(afterUnlock)

        // A new lock, a wrong password: typed, then wrong after the 6 s check; the key's cooldown follows.
        mac.screen = UnlockLockScreen(locked: true, displayAwake: true, fieldReady: true)
        rig.host.screenLockChanged(true)
        let relocked = await waitUntil(rig.pair) { rig.viewer.lockState?.epoch == 2 }
        #expect(relocked)
        #expect(rig.viewer.sendUnlock(try #require(DarkoUnlockRequest(requestID: 2, epoch: 2,
                                                                      password: Array("wrong-pw".utf8)))))
        let wrong = await waitUntil(rig.pair) { results.count == 4 }
        #expect(wrong)
        #expect(results.suffix(2).map(\.result) == [.typed, .wrongPassword])
        #expect(results.last?.retryAfterSec == UInt16(UnlockRateLimiter.cooldownAfterWrong))
        #expect(service.consecutiveWrong == 1)
        let limited = await waitUntil(rig.pair) { rig.viewer.lockState?.reason == .rateLimited }
        #expect(limited, "LOCK_STATE after the attempt: rate limited")
        #expect(rig.viewer.lockState?.canUnlock == false && (rig.viewer.lockState?.retryAfterSec ?? 0) > 0)

        // Refused without typing: rate limited, invalid, stale, not locked, and no service at all.
        func ask(_ id: UInt16, epoch: UInt16, _ password: String) async throws -> UnlockResultCode? {
            let before = results.count
            #expect(rig.viewer.sendUnlock(try #require(DarkoUnlockRequest(requestID: id, epoch: epoch,
                                                                          password: Array(password.utf8)))))
            _ = await waitUntil(rig.pair) { results.count > before }
            return results.count > before ? results.last?.result : nil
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
        #expect(service.counters.typed == 2 && service.counters.unlocked == 1 && service.counters.wrong == 1)

        // A malformed UNLOCK_REQUEST, both ways: dropped, and its length never logged.
        rig.queue.sync {
            rig.pair.viewer.sendDarkoExtension(sub: DarkoWire.Sub.unlockRequest,
                                               body: Array(repeating: 0x41, count: 17))
            rig.pair.host.sendDarkoExtension(sub: DarkoWire.Sub.unlockRequest, body: Array(repeating: 0x42, count: 9))
        }
        let dropped = await waitUntil(rig.pair) {
            rig.host.counters.malformedUnlockRequests == 1 && rig.viewerLog.lines.contains { $0.contains("malformed") }
        }
        #expect(dropped)
        #expect(rig.host.counters.malformedExtensions == 1)
        let malformed = (rig.hostLog.lines + rig.viewerLog.lines).filter { $0.contains("malformed") }
        #expect(malformed == ["darko: malformed UNLOCK_REQUEST dropped", "darko: malformed UNLOCK_REQUEST dropped"])
        let everything = rig.hostLog.lines + rig.viewerLog.lines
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

    // MARK: M2.3 All Screens

    /// Snapshots go on the bulk stream (`0xDB`) only, one chunk per interval, whole or not at all: the darko stream
    /// (`0xDA`) carries nothing but the sound meanwhile; a cancel stops a request mid-thumbnail; a bulk reset aborts
    /// the thumbnail in flight (`OVERVIEW_STATE failed`) and the next goes whole; the virtual and stage displays are
    /// never offered; a locked screen refuses; the session's end stops the pacer.
    @Test func m2_overview_bulkPacedCancelAndReset() async throws {
        let capturer = FakeCapturer(displays: [1, 2, 77, 88], imageBytes: 20_000)
        let made = M2Sources()
        let rig = M2Rig("overview", audio: true, capturer: capturer, makeAudioSource: { key, _, queue in
            made.append(key)
            return .source(SyntheticAudio(queue: queue, environment: [:], isolatedStarts: true),
                           line: "Audio: the test tone (test).")
        })
        rig.host.sendWindowAaCaps(DarkoWindowAaCaps(flags: [.accessibility, .stageEnabled], stageDisplayID: 77))
        rig.host.captureTargetChanged(windowID: 0, sharedDisplayID: 1, virtualDisplayID: 88)
        var thumbs: [OverviewThumbAssembler.Thumbnail] = []
        var states: [DarkoOverviewState] = []
        rig.viewer.onOverviewThumb = { thumbs.append($0) }
        rig.viewer.onOverviewState = { states.append($0) }
        rig.start()
        let sound = await waitUntil(rig.pair, timeout: 20) { rig.viewer.streamCounters.packets >= 5 }
        #expect(sound, "the sound flows on the darko stream")
        let packetsBefore = rig.viewer.streamCounters.packets

        // One request, every offered display.
        #expect(rig.viewer.requestOverview(DarkoOverviewRequest(seq: 1)))
        let both = await waitUntil(rig.pair) { thumbs.count == 2 }
        #expect(both)
        #expect(thumbs.map(\.displayID) == [1, 2], "the virtual (88) and stage (77) displays are never offered")
        #expect(thumbs.allSatisfy { $0.seq == 1 && $0.width == 320 && $0.height == 200 })
        #expect(thumbs.map(\.image) == [FakeCapturer.image(displayID: 1, bytes: 20_000),
                                        FakeCapturer.image(displayID: 2, bytes: 20_000)])
        #expect(states.map(\.status) == [.sending, .sending] && states.allSatisfy { $0.totalBytes == 20_000 })
        #expect(capturer.excludedSets.allSatisfy { $0 == [77, 88] })
        let chunks = rig.stream.thumbChunks
        #expect(chunks.count == 6, "20 000 bytes is three 8 KiB chunks a display")
        #expect(rig.host.bulkPacer?.counters.chunksSent == 6)
        #expect(rig.viewer.bulkCounters.chunks == 6 && rig.viewer.bulkCounters.thumbnails == 2)

        // Paced: never two chunks of a thumbnail less than about an interval apart.
        let interval = M2Rig.options.overviewChunkIntervalSeconds
        let times = rig.bulkTimes.times
        let gaps = zip(times, times.dropFirst()).map { $1.timeIntervalSince($0) }
        #expect(gaps.count == 5)
        #expect(gaps.allSatisfy { $0 >= interval * 0.5 }, "paced, not a burst: \(gaps)")
        #expect((times.last?.timeIntervalSince(times[0]) ?? 0) >= interval * 5 * 0.7)

        // Independent of 0xDA: the darko stream carried only sound, and the sound went on meanwhile.
        let bulk = Set(rig.stream.bulkSent)
        #expect(!rig.stream.sent.contains { bulk.contains($0) })
        #expect(rig.viewer.streamCounters.skippedUnknown == 0 && rig.viewer.streamCounters.malformed == 0)
        let soundGoesOn = await waitUntil(rig.pair) { rig.viewer.streamCounters.packets > packetsBefore + 3 }
        #expect(soundGoesOn)
        #expect(made.keys == [.test])

        // Cancel mid-thumbnail: nothing more of request 2, and no thumbnail of it.
        capturer.imageBytes = 100_000
        #expect(rig.viewer.requestOverview(DarkoOverviewRequest(seq: 2)))
        let started = await waitUntil(rig.pair) { rig.stream.thumbChunks.filter { $0.seq == 2 }.count >= 2 }
        #expect(started)
        #expect(rig.viewer.cancelOverview(seq: 2))
        let cancelled = await waitUntil(rig.pair) { (rig.host.bulkPacer?.counters.thumbnailsCancelled ?? 0) >= 1 }
        #expect(cancelled)
        await rig.idle(0.3)
        let sentOfTwo = rig.stream.thumbChunks.filter { $0.seq == 2 }.count
        #expect(sentOfTwo < 26, "13 chunks a display; the cancel cut them short (\(sentOfTwo))")
        #expect(!thumbs.contains { $0.seq == 2 })

        // A bulk reset mid-thumbnail: that one fails, the next goes whole on the reopened stream.
        #expect(rig.viewer.requestOverview(DarkoOverviewRequest(seq: 3)))
        let inFlight = await waitUntil(rig.pair) { rig.stream.thumbChunks.filter { $0.seq == 3 }.count >= 2 }
        #expect(inFlight)
        rig.viewer.darkoBulkStreamDidReset()
        rig.stream.resetBulk()
        let recovered = await waitUntil(rig.pair) {
            states.contains { $0.seq == 3 && $0.status == .failed } && thumbs.contains { $0.seq == 3 }
        }
        #expect(recovered)
        #expect(states.contains(DarkoOverviewState(seq: 3, displayID: 1, status: .failed)))
        #expect(thumbs.filter { $0.seq == 3 }.map(\.displayID) == [2])
        #expect(thumbs.first { $0.seq == 3 }?.image == FakeCapturer.image(displayID: 2, bytes: 100_000))
        #expect(rig.host.bulkPacer?.counters.thumbnailsAborted == 1)
        #expect(rig.viewer.bulkCounters.resets == 1)

        // Locked: refused, nothing captured.
        let capturesBefore = capturer.captureCount
        rig.host.screenLockChanged(true)
        #expect(rig.viewer.requestOverview(DarkoOverviewRequest(seq: 4)))
        let refused = await waitUntil(rig.pair) { states.contains { $0.seq == 4 } }
        #expect(refused)
        #expect(states.last == DarkoOverviewState(seq: 4, displayID: 0, status: .locked))
        #expect(capturer.captureCount == capturesBefore)
        rig.host.screenLockChanged(false)

        // The session's end stops the pacer mid-thumbnail.
        #expect(rig.viewer.requestOverview(DarkoOverviewRequest(seq: 5)))
        let fifth = await waitUntil(rig.pair) { rig.stream.thumbChunks.contains { $0.seq == 5 } }
        #expect(fifth)
        rig.host.sessionEnded()
        await rig.idle(0.05)
        let atEnd = rig.stream.bulkSent.count
        await rig.idle(0.2)
        #expect(rig.stream.bulkSent.count == atEnd, "nothing more after the session ended")
        rig.viewer.detach()
    }

    // MARK: M2.4 Per-window Aa

    /// `WINDOW_AA_CAPS` after `EXT_HELLO` and on change; `WINDOW_AA_SET` for the shared window through the Host's
    /// resizer (its `minClamped` state, the real scale, the request's seq), `notShared` for another window, `refused`
    /// without a resizer; the stage display is left out of All Screens.
    @Test func m2_windowAa_minClampedAndCaps() async throws {
        let rig = M2Rig("window-aa")
        let caps = DarkoWindowAaCaps(flags: [.accessibility, .stageAvailable, .stageEnabled], stageDisplayID: 77)
        rig.host.sendWindowAaCaps(caps)
        rig.host.captureTargetChanged(windowID: 42, sharedDisplayID: 1, virtualDisplayID: nil)
        var aaStates: [DarkoWindowAaState] = []
        rig.viewer.onWindowAaState = { aaStates.append($0) }
        rig.start()
        let capsArrived = await waitUntil(rig.pair) { rig.viewer.windowAaCaps == caps }
        #expect(capsArrived, "WINDOW_AA_CAPS follows EXT_HELLO")
        #expect(rig.host.counters.windowAaCapsSent == 1)
        #expect(rig.host.thumbnailer.excludedDisplayIDs().contains(77), "the stage is not an overview display")

        // No resizer: refused.
        #expect(rig.viewer.setWindowAa(DarkoWindowAaSet(seq: 1, windowID: 42, enabled: true, aaX100: 150,
                                                        paneWidth: 1000, paneHeight: 700)))
        let refused = await waitUntil(rig.pair) { aaStates.count == 1 }
        #expect(refused)
        #expect(aaStates.last?.status == .refused && aaStates.last?.seq == 1)

        // The resizer stops at the app's minimum: larger than asked, the scale actually in effect reported.
        var asked: [DarkoWindowAaSet] = []
        rig.host.onWindowAaSet = { set in
            asked.append(set)
            return DarkoWindowAaState(seq: 0, windowID: set.windowID, status: .applied, flags: [.minClamped],
                                      appliedAaX100: DarkoWindowAaState.appliedAaX100(paneWidth: set.paneWidth,
                                                                                      actualWidth: 1200),
                                      actualWidth: 1200, actualHeight: 800)
        }
        let set = DarkoWindowAaSet(seq: 2, windowID: 42, enabled: true, aaX100: 130, paneWidth: 1000, paneHeight: 700)
        #expect(set.aaX100 == 125, "snapped to a detent")
        #expect(rig.viewer.setWindowAa(set))
        let applied = await waitUntil(rig.pair) { aaStates.count == 2 }
        #expect(applied)
        #expect(asked == [set])
        let state = try #require(aaStates.last)
        #expect(state.seq == 2, "the request's seq, whatever the resizer said")
        #expect(state.status == .applied && state.flags.contains(.minClamped))
        #expect(state.appliedAaX100 == 83 && state.actualWidth == 1200 && state.actualHeight == 800)
        #expect(rig.viewer.windowAaState == state)

        // Another window than the one shared: notShared, the resizer not asked.
        #expect(rig.viewer.setWindowAa(DarkoWindowAaSet(seq: 3, windowID: 99, enabled: true, aaX100: 100,
                                                        paneWidth: 800, paneHeight: 600)))
        let notShared = await waitUntil(rig.pair) { aaStates.count == 3 }
        #expect(notShared)
        #expect(aaStates.last?.status == .notShared && aaStates.last?.seq == 3 && asked.count == 1)

        // The Host's own report, and caps sent only when they change.
        rig.host.sendWindowAaState(DarkoWindowAaState(seq: 0, windowID: 42, status: .off, flags: [.restorePending],
                                                      appliedAaX100: 0, actualWidth: 0, actualHeight: 0))
        let restore = await waitUntil(rig.pair) { aaStates.count == 4 }
        #expect(restore)
        #expect(aaStates.last?.flags == [.restorePending])
        rig.host.sendWindowAaCaps(caps)
        let staged = DarkoWindowAaCaps(flags: [.accessibility, .stageAvailable])
        rig.host.sendWindowAaCaps(staged)
        let capsChanged = await waitUntil(rig.pair) { rig.viewer.windowAaCaps == staged }
        #expect(capsChanged)
        #expect(rig.host.counters.windowAaCapsSent == 2)
        rig.end()
    }

    // MARK: M2.5 Input freshness lease

    /// End to end through both engines: the gate opens after a lease and a presented surface (the static desktop's
    /// checkpoint), input goes stamped; a 3-second blackout makes the late input expired at the Host, which lets go
    /// of the held button itself, while the Viewer shows "Connection paused" and drops new input (releases still
    /// go); after the link comes back, a fresh lease and a surface resync it; a display switch moves the generation.
    @Test func m2_inputLease_threeSecondBlackout() async throws {
        let rig = M2Rig("lease", linkRTT: { (rttUS: 100_000, jitterUS: 20_000) })
        var pauses: [ViewerInputPauseReason] = []
        var resumes = 0
        rig.viewer.onInputLeasePaused = { pauses.append($0) }
        rig.viewer.onInputLeaseResumed = { resumes += 1 }
        rig.start()
        let firstLease = await waitUntil(rig.pair) { rig.viewer.inputLeaseCounters.leasesReceived == 1 }
        #expect(firstLease, "INPUT_LEASE right after EXT_HELLO")
        #expect(!rig.viewer.inputLeaseOpen && !rig.viewer.inputLeasePaused)
        #expect(rig.host.inputLeaseStatus?.maxAgeMs == 520, "2·125 + 2·100 + 20 + 50 ms from the link's RTT")
        #expect(!rig.viewer.sendInput(kind: DarkoInputKind.move, x: 1, y: 1, a: 0, b: 0), "closed until resynced")

        // A second lease on an unchanged desktop is the checkpoint: resync, open.
        rig.heartbeat()
        let open = await waitUntil(rig.pair) {
            rig.viewer.inputLeaseOpen && rig.host.inputLeaseStatus?.awaitingResync == false
        }
        #expect(open)
        #expect(rig.host.counters.inputResyncsAccepted == 1 && rig.viewer.inputLeaseCounters.resyncsSent == 1)
        #expect(rig.host.counters.inputResyncAcksSent == 1 && rig.viewer.inputLeaseCounters.resyncAcksAccepted == 1)
        #expect(resumes == 1)

        // Pressed and moved, stamped and admitted.
        #expect(rig.viewer.sendInput(kind: DarkoInputKind.buttonDown, x: 10, y: 20, a: 1, b: 0))
        #expect(rig.viewer.sendInput(kind: DarkoInputKind.move, x: 30, y: 40, a: 0, b: 0))
        let admitted = await waitUntil(rig.pair) { rig.host.counters.inputsAdmitted == 2 }
        #expect(admitted)
        #expect(rig.inputs.real.map(\.kind) == [Int(DarkoInputKind.buttonDown), Int(DarkoInputKind.move)])
        #expect(rig.host.inputLeaseStatus?.heldButtons == [0])

        // The blackout: a move stamped now arrives 3 s late. The Host refuses it and lets go of the button itself.
        #expect(rig.viewer.sendInput(kind: DarkoInputKind.move, x: 50, y: 60, a: 0, b: 0))
        rig.clock.advance(ms: 3_000)
        let expired = await waitUntil(rig.pair) { rig.host.inputDropReasons[.expired] == 1 }
        #expect(expired)
        #expect(rig.inputs.real.count == 2, "the late move never reached the Mac")
        #expect(rig.inputs.synthetic == [M2Input(kind: 3, x: 30, y: 40, a: 1, b: 0, synthetic: true)],
                "button 0 up at the last accepted pointer")
        #expect(rig.host.inputLeaseStatus?.heldButtons == [])

        // The Viewer: "Connection paused" by its own poll, before anyone touches anything.
        let paused = await waitUntil(rig.pair) { rig.viewer.inputLeasePaused }
        #expect(paused)
        #expect(rig.viewer.inputLeasePauseReason == "Connection paused")
        #expect(pauses.last == .leaseExpired)
        #expect(!rig.viewer.sendInput(kind: DarkoInputKind.move, x: 70, y: 70, a: 0, b: 0))
        #expect(!rig.viewer.sendInput(kind: DarkoInputKind.keyDown, x: 0, y: 0, a: 0, b: 0))
        #expect(rig.viewer.sendInput(kind: DarkoInputKind.buttonUp, x: 70, y: 70, a: 1, b: 0), "releases still go")
        let releaseRefused = await waitUntil(rig.pair) { rig.host.inputDropReasons[.expired] == 2 }
        #expect(releaseRefused, "its token aged out too; nothing is let go of twice")
        #expect(rig.inputs.synthetic.count == 1)

        // The link is back: a fresh lease, then a presented surface, resync it.
        let leasesBefore = rig.viewer.inputLeaseCounters.leasesReceived
        rig.heartbeat()
        let fresh = await waitUntil(rig.pair) { rig.viewer.inputLeaseCounters.leasesReceived > leasesBefore }
        #expect(fresh)
        #expect(rig.viewer.inputLeasePaused, "a lease alone doesn't reopen: the surface must follow it")
        rig.viewer.picturePresented(captureTimestampsUS: [], presentedUS: 0)
        let resumed = await waitUntil(rig.pair) {
            !rig.viewer.inputLeasePaused && rig.host.counters.inputResyncsAccepted == 2
        }
        #expect(resumed)
        #expect(rig.viewer.inputLeasePauseReason == nil && rig.viewer.inputLeaseOpen && resumes == 2)
        #expect(rig.viewer.sendInput(kind: DarkoInputKind.move, x: 80, y: 80, a: 0, b: 0))
        let flowing = await waitUntil(rig.pair) { rig.host.counters.inputsAdmitted == 3 }
        #expect(flowing)

        // A display switch: a move stamped before it is stale; the Viewer resyncs on the new generation.
        #expect(rig.viewer.sendInput(kind: DarkoInputKind.move, x: 90, y: 90, a: 0, b: 0))
        rig.host.invalidateInputGeneration(reason: .displaySwitch)
        let stale = await waitUntil(rig.pair) {
            rig.host.inputDropReasons[.staleGeneration] == 1 && rig.viewer.inputLeasePaused
        }
        #expect(stale)
        #expect(pauses.last == .generationChanged)
        #expect(rig.viewer.inputLeasePauseReason == "Resyncing with the Mac…")
        rig.viewer.picturePresented(captureTimestampsUS: [], presentedUS: 0)
        let generationTwo = await waitUntil(rig.pair) {
            rig.viewer.inputLeaseOpen && rig.host.inputLeaseStatus?.generation == 2
                && rig.host.inputLeaseStatus?.awaitingResync == false
        }
        #expect(generationTwo)

        // A window switch on the Host moves it again.
        rig.host.captureTargetChanged(windowID: 5, sharedDisplayID: 1, virtualDisplayID: nil)
        let generationThree = await waitUntil(rig.pair) { rig.host.inputLeaseStatus?.generation == 3 }
        #expect(generationThree)
        #expect(rig.host.counters.inputGenerationsInvalidated == 2)
        #expect(rig.viewer.inputLeaseCounters.dropped >= 3 && rig.viewer.inputLeaseCounters.stamped >= 6)
        rig.end()
    }

    /// Astra's live recovery race, end to end: after a blackout the Viewer's first `INPUT_RESYNC` is held up on its
    /// way out (the Viewer → Host direction stalls while leases still arrive) until its token has aged out at the Host.
    /// The Viewer stays closed, with no `onInputLeaseResumed`, the whole time; the Host answers with a new generation's
    /// lease and no `INPUT_RESYNC_ACK`; the Viewer resyncs on generation 2 (the unchanged desktop's checkpoint),
    /// reopens on the correlated ack, and a click 5 ms after `onInputLeaseResumed` is admitted exactly once.
    @Test func m2_inputLease_expiredResyncWaitsForCorrelatedAck() async throws {
        let rig = M2Rig("resyncAck", linkRTT: { (rttUS: 100_000, jitterUS: 20_000) }, holdableViewerSends: true)
        let host = rig.host
        var resumedOn: [DarkoHostSession.InputLeaseStatus?] = []
        rig.viewer.onInputLeaseResumed = { resumedOn.append(host.inputLeaseStatus) }
        rig.start()
        let firstLease = await waitUntil(rig.pair) { rig.viewer.inputLeaseCounters.leasesReceived == 1 }
        #expect(firstLease)
        rig.heartbeat()
        let open = await waitUntil(rig.pair) {
            rig.viewer.inputLeaseOpen && rig.host.counters.inputLeaseAcksReceived == 3
        }
        #expect(open && resumedOn.count == 1 && rig.host.counters.inputResyncAcksSent == 1)
        #expect(rig.host.counters.inputLeaseAcksValid == 3 && rig.viewer.inputLeaseCounters.leaseAcksSent == 3)

        // A 3 s blackout: the Viewer's own poll shows "Connection paused".
        rig.clock.advance(ms: 3_000)
        let paused = await waitUntil(rig.pair) { rig.viewer.inputLeasePaused }
        #expect(paused)

        // The link comes back toward the Viewer; its way out stays slow.
        rig.holdViewerSends()
        rig.heartbeat()
        let recovery = await waitUntil(rig.pair) { rig.viewer.inputLeaseCounters.leasesReceived == 4 }
        #expect(recovery)
        rig.viewer.picturePresented(captureTimestampsUS: [], presentedUS: 0) // INPUT_RESYNC, held up on its way
        #expect(rig.viewer.inputLeaseCounters.resyncsSent == 2)
        #expect(!rig.viewer.inputLeaseOpen && rig.viewer.inputLeasePaused && resumedOn.count == 1,
                "closed until the Host confirms the resync")
        // The click 5 ms later is dropped right here instead of going out to be refused.
        rig.clock.advance(ms: 5)
        #expect(!rig.viewer.sendInput(kind: DarkoInputKind.buttonDown, x: 5, y: 5, a: 1, b: 0))
        // Fresh leases keep arriving for 625 ms while the resync waits; the Viewer waits with it.
        for i in 1 ... 5 {
            rig.clock.advance(ms: 125)
            rig.heartbeat()
            let arrived = await waitUntil(rig.pair) { rig.viewer.inputLeaseCounters.leasesReceived == 4 + i }
            #expect(arrived)
        }
        #expect(!rig.viewer.inputLeaseOpen && rig.viewer.inputLeasePaused && resumedOn.count == 1)
        #expect(rig.viewer.inputLeaseCounters.resyncsSent == 2 && rig.host.counters.inputResyncsAccepted == 1)

        // The way out recovers: the resync reaches the Host 630 ms after its token was issued (limit 520 ms). A new
        // generation and its lease, no ack; the Viewer resyncs on it and opens on that resync's ack.
        rig.releaseViewerSends()
        let resumed = await waitUntil(rig.pair) { resumedOn.count == 2 }
        #expect(resumed)
        #expect(rig.host.counters.inputResyncsRestarted == 1 && rig.host.counters.inputResyncsAccepted == 2)
        #expect(rig.host.counters.inputResyncAcksSent == 2, "no ack for the resync that restarted the generation")
        #expect(rig.viewer.inputLeaseCounters.resyncsSent == 3 && rig.viewer.inputLeaseCounters.resyncAcksAccepted == 2)
        let status = try #require(resumedOn.last ?? nil)
        #expect(status.generation == 2 && !status.awaitingResync, "reopened only once the Host admits generation 2")

        // A click 5 ms after onInputLeaseResumed: admitted, exactly once.
        rig.clock.advance(ms: 5)
        #expect(rig.viewer.sendInput(kind: DarkoInputKind.buttonDown, x: 300, y: 400, a: 1, b: 0))
        #expect(rig.viewer.sendInput(kind: DarkoInputKind.buttonUp, x: 300, y: 400, a: 1, b: 0))
        let clicked = await waitUntil(rig.pair) { rig.inputs.real.count == 2 }
        #expect(clicked)
        await rig.idle(0.1)
        #expect(rig.inputs.real.map(\.kind) == [Int(DarkoInputKind.buttonDown), Int(DarkoInputKind.buttonUp)])
        #expect(rig.host.inputDropReasons[.staleGeneration] == nil && rig.host.counters.inputsRefused == 0)
        #expect(rig.inputs.synthetic.isEmpty)
        rig.end()
    }

    /// Astra's held-input blackout, end to end: the Viewer holds a drag's mouse-down and Escape when a total blackout
    /// silences both directions for 3 s. On its heartbeat the Host lets go of both itself (mouse-up at the last
    /// accepted pointer, then Escape up) once the Viewer's echoes have been gone for the age limit (520 ms here), not
    /// when the link comes back; the Viewer's own ups, arriving at 3.5 s, are refused; input resumes after a resync.
    @Test func m2_inputLease_heldInputBlackoutWatchdog() async throws {
        let rig = M2Rig("watchdog", linkRTT: { (rttUS: 100_000, jitterUS: 20_000) })
        rig.start()
        let firstLease = await waitUntil(rig.pair) { rig.viewer.inputLeaseCounters.leasesReceived == 1 }
        #expect(firstLease)
        rig.heartbeat()
        let open = await waitUntil(rig.pair) { rig.viewer.inputLeaseOpen }
        #expect(open && rig.host.inputLeaseStatus?.maxAgeMs == 520)

        // The drag's mouse-down, a move, and Escape, held.
        #expect(rig.viewer.sendInput(kind: DarkoInputKind.buttonDown, x: 10, y: 20, a: 1, b: 0))
        #expect(rig.viewer.sendInput(kind: DarkoInputKind.move, x: 30, y: 40, a: 0, b: 0))
        #expect(rig.viewer.sendInput(kind: DarkoInputKind.keyDown, x: 53, y: 0, a: 0, b: 0))
        let held = await waitUntil(rig.pair) { rig.host.inputLeaseStatus?.heldKeys == [53] }
        #expect(held && rig.host.inputLeaseStatus?.heldButtons == [0] && rig.inputs.real.count == 3)

        // Total blackout: not a packet gets through either way. The Host's heartbeat keeps ticking.
        rig.silence(true)
        var firedAtMs: UInt64?
        for elapsed in stride(from: UInt64(125), through: 3_000, by: 125) {
            rig.clock.advance(ms: 125)
            rig.heartbeat()
            if firedAtMs == nil, rig.host.counters.heldInputDeadlinesExpired > 0 { firedAtMs = elapsed }
        }
        #expect(firedAtMs == 625, "the first heartbeat past the 520 ms age limit, not when the link comes back")
        #expect(rig.inputs.synthetic == [M2Input(kind: 3, x: 30, y: 40, a: 1, b: 0, synthetic: true),
                                         M2Input(kind: 6, x: 53, y: 0, a: 0, b: 0, synthetic: true)],
                "exactly one mouse-up at the last accepted pointer and one Escape up")
        #expect(rig.host.counters.heldInputDeadlinesExpired == 1 && rig.host.counters.inputGenerationsInvalidated == 1)
        #expect(rig.host.inputLeaseStatus?.generation == 2)
        #expect(rig.host.inputLeaseStatus?.heldButtons == [] && rig.host.inputLeaseStatus?.heldKeys == [])

        // 3.5 s: the link is back and the Viewer's own ups (stamped with its last, old-generation lease) get through.
        rig.clock.advance(ms: 500)
        rig.silence(false)
        let paused = await waitUntil(rig.pair) { rig.viewer.inputLeasePaused }
        #expect(paused)
        #expect(rig.viewer.sendInput(kind: DarkoInputKind.buttonUp, x: 600, y: 600, a: 1, b: 0), "releases still go")
        #expect(rig.viewer.sendInput(kind: DarkoInputKind.keyUp, x: 53, y: 0, a: 0, b: 0))
        let refused = await waitUntil(rig.pair) { rig.host.inputDropReasons[.staleGeneration] == 2 }
        #expect(refused, "the late ups are refused")
        #expect(rig.inputs.synthetic.count == 2 && rig.inputs.real.count == 3, "nothing let go of twice")

        // Generation 2's lease, a surface, the resync and its ack: input flows again.
        rig.heartbeat()
        let g2 = await waitUntil(rig.pair) { rig.viewer.inputLeaseCounters.leasesReceived == 4 }
        #expect(g2)
        rig.viewer.picturePresented(captureTimestampsUS: [], presentedUS: 0)
        let resumed = await waitUntil(rig.pair) {
            rig.viewer.inputLeaseOpen && rig.host.inputLeaseStatus?.awaitingResync == false
        }
        #expect(resumed && rig.host.inputLeaseStatus?.generation == 2)
        #expect(rig.viewer.sendInput(kind: DarkoInputKind.buttonDown, x: 1, y: 2, a: 1, b: 0))
        let pressed = await waitUntil(rig.pair) { rig.host.inputLeaseStatus?.heldButtons == [0] }
        #expect(pressed && rig.inputs.real.count == 4)
        rig.end()
    }

    /// A healthy, unchanged desktop: the Viewer holds a drag and ⇧ for six seconds with no picture and no input,
    /// only the heartbeat's leases and their `INPUT_LEASE_ACK` echoes. Nothing is let go of; the real ups end it.
    @Test func m2_inputLease_staticDesktopHeldInputStaysHeld() async throws {
        let rig = M2Rig("echo", linkRTT: { (rttUS: 100_000, jitterUS: 20_000) })
        rig.start()
        let firstLease = await waitUntil(rig.pair) { rig.viewer.inputLeaseCounters.leasesReceived == 1 }
        #expect(firstLease)
        rig.heartbeat()
        let open = await waitUntil(rig.pair) { rig.viewer.inputLeaseOpen }
        #expect(open)
        #expect(rig.viewer.sendInput(kind: DarkoInputKind.buttonDown, x: 10, y: 20, a: 1, b: 0))
        #expect(rig.viewer.sendInput(kind: DarkoInputKind.keyDown, x: 56, y: 0, a: 0, b: 0))
        let held = await waitUntil(rig.pair) { rig.host.inputLeaseStatus?.heldKeys == [56] }
        #expect(held)

        let validBefore = rig.host.counters.inputLeaseAcksValid
        for i in 1 ... 48 { // six seconds of 125 ms heartbeats
            rig.clock.advance(ms: 125)
            rig.heartbeat()
            let echoed = await waitUntil(rig.pair) { rig.host.counters.inputLeaseAcksValid == validBefore + i }
            guard echoed else {
                Issue.record("no echo for heartbeat \(i)")
                break
            }
        }
        #expect(rig.host.counters.heldInputDeadlinesExpired == 0 && rig.inputs.synthetic.isEmpty)
        #expect(rig.host.inputLeaseStatus?.heldButtons == [0] && rig.host.inputLeaseStatus?.heldKeys == [56])
        #expect(rig.host.inputLeaseStatus?.generation == 1)
        #expect(rig.viewer.inputLeaseOpen && !rig.viewer.inputLeasePaused)

        #expect(rig.viewer.sendInput(kind: DarkoInputKind.buttonUp, x: 10, y: 20, a: 1, b: 0))
        #expect(rig.viewer.sendInput(kind: DarkoInputKind.keyUp, x: 56, y: 0, a: 0, b: 0))
        let released = await waitUntil(rig.pair) { rig.host.inputLeaseStatus?.heldKeys == [] }
        #expect(released && rig.host.inputLeaseStatus?.heldButtons == [])
        #expect(rig.inputs.real.map(\.kind) == [2, 5, 3, 6] && rig.inputs.synthetic.isEmpty)
        rig.end()
    }

    /// Agent input (`0x80`) passes both gates untouched, stamp or no stamp, open gate or not; an unstamped person's
    /// input is refused.
    @Test func m2_inputLease_agentBypass() async {
        let rig = M2Rig("agent")
        rig.start()
        let leased = await waitUntil(rig.pair) { rig.viewer.inputLeaseCounters.leasesReceived == 1 }
        #expect(leased)
        #expect(!rig.viewer.inputLeaseOpen)
        let agentMove = DarkoInputKind.move | DarkoInputKind.agentFlag
        #expect(isAllow(rig.viewer.prepareInput(kind: agentMove)), "agent input is never stamped nor dropped")
        #expect(rig.viewer.sendInput(kind: agentMove, x: 5, y: 6, a: 0, b: 0))
        let passed = await waitUntil(rig.pair) { rig.host.counters.agentInputsPassed == 1 }
        #expect(passed)
        #expect(rig.inputs.real.map(\.kind) == [Int(agentMove)])
        #expect(rig.viewer.inputLeaseCounters.stamped == 0)

        // A person's input without a stamp (straight onto the engine): refused, nothing injected.
        rig.queue.sync { rig.pair.viewer.sendInput(kind: DarkoInputKind.move, x: 1, y: 2, a: 0, b: 0) }
        let refused = await waitUntil(rig.pair) { rig.host.inputDropReasons[.missingStamp] == 1 }
        #expect(refused)
        #expect(rig.inputs.real.count == 1)
        rig.end()
    }

    // MARK: M2.6 Sound, path and RTT

    /// The path's away and the scene's foreground are separate settings of the sound's output; the display's refresh,
    /// the stream's frame rate and the link's round trip reach it.
    @Test func m2_audio_awayVersusSceneActive_andRTT() async {
        let queue = DispatchQueue(label: "test.engine.m2.away")
        let playback = RecordingPlayback()
        let viewer = DarkoViewerSession(fidelityMode: .hybridAuto, audioEnabled: true, playback: playback)
        let pair = queue.sync { DarkoPair(queue: queue, width: 128, height: 128, video: false) }
        viewer.attach(engine: pair.viewer, queue: queue, away: true)
        #expect(playback.startsAway == [true] && viewer.isAway)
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
        #expect(newEvents { viewer.setStreamFPS(59.94) } == [.streamFPS(60)])
        #expect(newEvents { viewer.updateTransportRTT(12_400) } == [.rtt(12)])
        #expect(newEvents { viewer.updateTransportRTT(nil) } == [.rtt(nil)])

        // What counts as an away path.
        #expect(!DarkoViewerSession.isAwayPath(.directUDP))
        #expect(DarkoViewerSession.isAwayPath(PacketPathInfo(kind: .udp, isRemotePath: true)))
        #expect(DarkoViewerSession.isAwayPath(PacketPathInfo(kind: .ice, isRemotePath: false)))
        #expect(DarkoViewerSession.isAwayPath(PacketPathInfo(kind: .udp, route: .relayed, relayProtocol: .udp,
                                                             isRemotePath: false)))

        viewer.detach()
        #expect(playback.events.last == .ended)
        viewer.attach(engine: pair.viewer, queue: queue)
        #expect(playback.startsAway == [true, false])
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
        #expect(sender.counters.packetsDroppedForBacklog == 1 && sender.counters.messagesSent == 1)
        stream.backlogFull = false
        sender.send(Data([AudioStreamMessage.typePackets, 1]))
        #expect(stream.sent.count == 2 && sender.counters.messagesSent == 2)

        // A window not picked yet.
        let waiting = AudioSourcePolicy.decide(
            AudioSourceInputs(enabled: true, requestSource: .followSharedContent, sharedDisplayID: 1,
                              awaitingWindowSelection: true),
            testTone: false, loopback: .excludeViewer, viewerBundleIDs: [])
        #expect(waiting.key == nil && waiting.status == .off)
        #expect(waiting.reason == AudioSourcePolicy.awaitingWindowSelectionReason)
        let wholeMac = AudioSourcePolicy.decide(
            AudioSourceInputs(enabled: true, requestSource: .wholeMac, sharedDisplayID: 1,
                              awaitingWindowSelection: true),
            testTone: false, loopback: .excludeViewer, viewerBundleIDs: [])
        #expect(wholeMac.key == .desktop(display: 1), "the whole Mac doesn't wait for a window")

        // One source at the session's start, for the target that settled.
        var options = M2Rig.options
        options.testTone = false
        options.captureTargetDebounceSeconds = 0.6
        let made = M2Sources()
        let rig = M2Rig("single-start", options: options, audio: true, makeAudioSource: { key, _, queue in
            made.append(key)
            return .source(SyntheticAudio(queue: queue, environment: [:], isolatedStarts: true),
                           line: "Audio: a stand-in (test).")
        })
        rig.start()
        await rig.idle(0.05)   // the handshake's AUDIO_SET reaches the Host's main actor first
        #expect(rig.host.viewerSpeaksDarko && made.keys.isEmpty, "no source before the first target")
        rig.host.captureTargetChanged(windowID: 0, sharedDisplayID: 7, virtualDisplayID: nil)
        let started = await waitUntil(rig.pair) { !made.keys.isEmpty }
        #expect(started)
        await rig.idle(0.5)
        #expect(made.keys == [.desktop(display: 7)], "one SCStream, for the settled target")
        rig.end()
    }

    /// On a relayed path, Hybrid and Compressed are capped at the relay ceiling (each cap the stricter), Strict
    /// never; the cap follows the path live.
    @Test func m2_relayedPath_bitrateCeiling() async {
        let ceiling = DarkoHostSession.relayedDefaultCeiling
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
        let rig = M2Rig("relay", path: relayed)
        rig.start()
        let capped = await waitUntil(rig.pair) { rig.host.viewerSpeaksDarko }
        #expect(capped)
        #expect(rig.host.isRelayedPath)
        #expect(rig.host.knobs.encoderCeilingKbps == 3500)
        #expect(rig.queue.sync { rig.pair.host.rateLimit } == .capped(bytesPerSecond: 1500 * 125))
        #expect(rig.host.encoderCeilingBitsPerSecond == 3_500_000)
        rig.stream.pathInfo = .directUDP
        let direct = await waitUntil(rig.pair) { !rig.host.isRelayedPath }
        #expect(direct)
        #expect(rig.host.knobs.encoderCeilingKbps == nil)
        #expect(rig.queue.sync { rig.pair.host.rateLimit } == rig.initialRateLimit)
        #expect(rig.host.counters.relayCeilingChanges == 1)
        rig.viewer.fidelityMode = .strictLossless
        let strictApplied = await waitUntil(rig.pair) { rig.host.fidelity.mode == .strictLossless }
        #expect(strictApplied)
        rig.stream.pathInfo = relayed
        let relayedAgain = await waitUntil(rig.pair) { rig.host.isRelayedPath }
        #expect(relayedAgain)
        #expect(rig.host.knobs.encoderCeilingKbps == nil && rig.host.knobs.tileCapKbps == nil)
        #expect(rig.queue.sync { rig.pair.host.rateLimit } == rig.initialRateLimit)
        rig.end()
    }
}

// MARK: - The M2 rig

/// One Host session and one Viewer session on a `DarkoPair` (no video), the darko and bulk streams forwarded to
/// the Viewer, the lease on a shared virtual clock, and the Host's input (real and synthetic) recorded.
@MainActor
private final class M2Rig {
    /// Short timers; the lease's heartbeat by hand (`heartbeat()`).
    static var options: DarkoHostSession.Options {
        var o = DarkoHostSession.Options.forTests
        o.inputLeaseAutoHeartbeat = false
        o.lockPollSeconds = 0.05
        o.overviewChunkIntervalSeconds = 0.02
        return o
    }

    let queue: DispatchQueue
    let pair: DarkoPair
    let stream: TestDarkoStream
    let host: DarkoHostSession
    let viewer: DarkoViewerSession
    let playback: RecordingPlayback
    let clock: LeaseClock
    let inputs: M2InputLog
    let hostLog: M2Lines
    let viewerLog: M2Lines
    let bulkTimes: M2Times
    let initialRateLimit: RateLimit
    /// With `holdableViewerSends`: the queue the Viewer session sends to the Host through (targeting `queue`), so a
    /// test can hold its outbound direction back (`holdViewerSends`) while the Host's messages still arrive.
    let viewerSends: DispatchQueue?

    init(_ label: String, options: DarkoHostSession.Options = M2Rig.options, viewerFeatures: DarkoFeatures = .all,
         audio: Bool = false, capturer: (any OverviewCapturing)? = nil, path: PacketPathInfo = .directUDP,
         linkRTT: DarkoHostSession.LinkRTTLookup? = nil, holdableViewerSends: Bool = false,
         makeAudioSource: DarkoHostSession.AudioSourceMaker? = nil) {
        let queue = DispatchQueue(label: "test.engine.m2.\(label)")
        let clock = LeaseClock()
        let playback = RecordingPlayback()
        let viewer = DarkoViewerSession(fidelityMode: .hybridAuto, audioEnabled: audio, features: viewerFeatures,
                                        playback: playback)
        viewer.leaseClock = { clock.nowUS }
        let viewerLog = M2Lines()
        viewer.onLog = { viewerLog.append($0) }
        let bulkTimes = M2Times()
        let stream = TestDarkoStream(forward: { [weak viewer] data in
            viewer?.receiveDarkoStream(data, arrivalUS: HostClock.nowUS)
        }, bulkForward: { [weak viewer] data in
            bulkTimes.append(Date())
            viewer?.receiveDarkoBulkStream(data)
        })
        stream.pathInfo = path
        let pair = queue.sync { DarkoPair(queue: queue, width: 256, height: 256, video: false) }
        let host = DarkoHostSession(encodeQueue: queue, options: options, makeAudioSource: makeAudioSource,
                                    clock: { clock.nowUS }, overviewCapturer: capturer,
                                    screenRecordingAllowed: { true })
        let hostLog = M2Lines()
        host.onLog = { hostLog.append($0) }
        host.sessionBegan(darkoStream: stream, peer: DarkoPeer())
        let inputs = M2InputLog()
        let initialRateLimit = queue.sync {
            let initial = pair.host.rateLimit
            pair.host.onInput = { kind, x, y, a, b in
                inputs.append(M2Input(kind: kind, x: x, y: y, a: a, b: b, synthetic: false))
            }
            host.configure(engine: pair.host, darkoStream: stream, linkRTT: linkRTT,
                           injectSyntheticRelease: { kind, x, y, a, b in
                               inputs.append(M2Input(kind: Int(kind), x: Int(x), y: Int(y), a: Int(a), b: Int(b),
                                                     synthetic: true))
                           }) { _ in }
            return initial
        }
        let viewerSends = holdableViewerSends
            ? DispatchQueue(label: "test.engine.m2.\(label).viewerSends", target: queue) : nil
        viewer.attach(engine: pair.viewer, queue: viewerSends ?? queue)
        self.viewerSends = viewerSends
        self.queue = queue
        self.pair = pair
        self.stream = stream
        self.host = host
        self.viewer = viewer
        self.playback = playback
        self.clock = clock
        self.inputs = inputs
        self.hostLog = hostLog
        self.viewerLog = viewerLog
        self.bulkTimes = bulkTimes
        self.initialRateLimit = initialRateLimit
    }

    func start() {
        let pair = pair
        queue.sync { pair.start() }
    }

    func end() {
        viewer.detach()
        host.sessionEnded()
    }

    /// One heartbeat now, by hand: the held-input watchdog, then `INPUT_LEASE`.
    func heartbeat() {
        let host = host
        queue.sync { host.heartbeatInputLease() }
    }

    /// The Viewer's outbound direction stalls: what its session sends waits, in order (`holdableViewerSends`).
    func holdViewerSends() { viewerSends?.suspend() }
    /// …and flows again.
    func releaseViewerSends() { viewerSends?.resume() }

    /// A total blackout: everything sent either way vanishes while on.
    func silence(_ on: Bool) {
        let link = pair.link
        queue.sync {
            link.silenceAToB = on
            link.silenceBToA = on
        }
    }

    /// Runs the pair and the main queue for `seconds`.
    func idle(_ seconds: Double) async {
        _ = await waitUntil(pair, timeout: seconds) { false }
    }

    /// The `DARKO_EXT` sub-ops the Viewer received, in order.
    var subsToViewer: [UInt8] {
        let pair = pair
        return queue.sync {
            pair.viewerReceived.compactMap { if case .darkoExtension(let sub, _) = $0 { sub } else { nil } }
        }
    }
}

private func isDrop(_ action: ViewerController.PreparedInputAction) -> Bool {
    if case .drop = action { true } else { false }
}

private func isAllow(_ action: ViewerController.PreparedInputAction) -> Bool {
    if case .allow = action { true } else { false }
}

private struct M2Input: Equatable, Sendable {
    var kind: Int
    var x: Int
    var y: Int
    var a: Int
    var b: Int
    var synthetic: Bool
}

/// What reached the Mac: the engine's `onInput` and the session's synthetic releases (engine queue).
private final class M2InputLog: Sendable {
    private let log = OSAllocatedUnfairLock<[M2Input]>(initialState: [])

    func append(_ input: M2Input) {
        log.withLock { $0.append(input) }
    }

    var real: [M2Input] { log.withLock { $0.filter { !$0.synthetic } } }
    var synthetic: [M2Input] { log.withLock { $0.filter(\.synthetic) } }
}

private final class M2Lines: Sendable {
    private let log = OSAllocatedUnfairLock<[String]>(initialState: [])

    func append(_ line: String) {
        log.withLock { $0.append(line) }
    }

    var lines: [String] { log.withLock { $0 } }
}

private final class M2Times: Sendable {
    private let log = OSAllocatedUnfairLock<[Date]>(initialState: [])

    func append(_ date: Date) {
        log.withLock { $0.append(date) }
    }

    var times: [Date] { log.withLock { $0 } }
}

/// The audio sources a Host session made (main).
@MainActor
private final class M2Sources {
    var keys: [AudioKey] = []

    func append(_ key: AudioKey) {
        keys.append(key)
    }
}

/// All Screens' snapshots, made up: each display's image is a pattern of `imageBytes` bytes.
final class FakeCapturer: OverviewCapturing, Sendable {
    private struct State {
        var displays: [UInt32]
        var imageBytes: Int
        var excluded: [Set<UInt32>] = []
        var excludedWindows: [Set<CGWindowID>] = []
        var captures = 0
    }
    private let state: OSAllocatedUnfairLock<State>

    init(displays: [UInt32], imageBytes: Int) {
        state = OSAllocatedUnfairLock(initialState: State(displays: displays, imageBytes: imageBytes))
    }

    var imageBytes: Int {
        get { state.withLock { $0.imageBytes } }
        set { state.withLock { $0.imageBytes = newValue } }
    }

    var excludedSets: [Set<UInt32>] { state.withLock { $0.excluded } }
    /// The windows each capture left out.
    var excludedWindowSets: [Set<CGWindowID>] { state.withLock { $0.excludedWindows } }
    var captureCount: Int { state.withLock { $0.captures } }

    static func image(displayID: UInt32, bytes: Int) -> Data {
        Data((0..<bytes).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ Int(displayID) &* 7) })
    }

    func displayIDs(excluding excluded: Set<UInt32>) async throws -> [UInt32] {
        state.withLock { s in
            s.excluded.append(excluded)
            return s.displays.filter { !excluded.contains($0) }
        }
    }

    func capture(displayID: UInt32, maxSide: Int, quality: Double,
                 excludingWindows excludedWindows: Set<CGWindowID>) async throws -> OverviewCapture {
        let bytes = try state.withLock { s -> Int in
            guard s.displays.contains(displayID) else { throw OverviewCaptureError.noSuchDisplay(displayID) }
            s.captures += 1
            s.excludedWindows.append(excludedWindows)
            return s.imageBytes
        }
        return OverviewCapture(image: Self.image(displayID: displayID, bytes: bytes), width: 320, height: 200,
                               capturedAtUS: 1)
    }
}

/// The Mac's lock screen and keyboard as `HostUnlockService` sees them, on a virtual clock (main).
@MainActor
private final class FakeMac: UnlockPasswordTyping {
    var screen = UnlockLockScreen(locked: false, displayAwake: true, fieldReady: true)
    var clock: TimeInterval = 1_000
    var correctPassword: [UInt8] = []
    /// What was typed, as text (the test's own copy).
    var typed: [String] = []
    var wakes = 0

    func type(password: [UInt8]) {
        typed.append(String(decoding: password, as: UTF8.self))
        if !correctPassword.isEmpty, password == correctPassword { screen.locked = false }
    }

    func environment(defaults: UserDefaults) -> HostUnlockService.Environment {
        HostUnlockService.Environment(
            probe: { [unowned self] in self.screen },
            settingEnabled: { true },
            accessibilityTrusted: { true },
            typer: self,
            wakeDisplay: { [unowned self] in self.wakes += 1 },
            clock: { [unowned self] in self.clock },
            sleep: { [unowned self] seconds in
                self.clock += seconds
                await Task.yield()
            },
            defaults: defaults)
    }
}
