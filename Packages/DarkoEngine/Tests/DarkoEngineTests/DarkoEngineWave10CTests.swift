import CoreGraphics
import Foundation
import os
import Testing
import GlassActCore
import GlassActSession
import GlassActTransport
import GlassActWire
import DarkoCore
import DarkoAudioHost
import DarkoHostEngine
@testable import DarkoViewerEngine

// Wave 10C: the input lease off the main actor (each lease taken in and echoed on the controller's queue at its
// arrival, while main is alive), no blackout at the first lease or at a pure capture-scale change, and the
// lossless-keyframe poll only where something waits for that keyframe.

extension DarkoEngineTests {
    // MARK: The echo at arrival, and its watchdog

    /// Main is busy (a session window being made, a menu open): a lease is still echoed the moment it arrives, from
    /// the controller's queue, and main takes it in later without echoing it twice.
    @Test func w10c_leaseIsEchoedAtArrivalWhileMainIsBusy() async throws {
        let rig = W10Rig("echo")
        try await rig.startAndOpen()
        let acks = rig.host.counters.inputLeaseAcksReceived
        let received = rig.viewer.inputLeaseCounters.leasesReceived
        let offMain = rig.viewer.inputLeaseCounters.leaseAcksSentOffMain
        rig.heartbeat()
        // Only the engines' queue runs: main does nothing until this loop ends.
        for _ in 0 ..< 50 where rig.host.counters.inputLeaseAcksReceived == acks { rig.runQueueOnly(ms: 20) }
        #expect(rig.host.counters.inputLeaseAcksReceived == acks + 1, "echoed at arrival, without main")
        #expect(rig.viewer.inputLeaseCounters.leasesReceived == received, "main hasn't taken it in yet")
        // Main catches up: the gate has it, at its arrival; no second echo.
        await rig.idle(0.2)
        #expect(rig.viewer.inputLeaseCounters.leasesReceived == received + 1)
        #expect(rig.viewer.inputLeaseCounters.leaseAcksSentOffMain == offMain + 1)
        #expect(rig.host.counters.inputLeaseAcksReceived == acks + 1 && rig.host.counters.inputLeaseAcksValid == acks + 1)
        #expect(rig.viewer.inputLeaseOpen)
        rig.end()
    }

    /// Main quiet past `mainAliveWindowUS` (a wedged UI): the queue echoes nothing, so the Host's held-input watchdog
    /// can let go of what it holds; main echoes as it takes the lease in once it is back.
    @Test func w10c_staleMainLeavesTheEchoToMain() async throws {
        let rig = W10Rig("watchdog")
        try await rig.startAndOpen()
        let acks = rig.host.counters.inputLeaseAcksReceived
        let offMain = rig.viewer.inputLeaseCounters.leaseAcksSentOffMain
        let sent = rig.viewer.inputLeaseCounters.leaseAcksSent
        // Main last showed it was alive 2.5 s ago by the lease clock; nothing on main runs before the lease arrives.
        rig.clock.advance(ms: 2_500)
        rig.heartbeat()
        for _ in 0 ..< 30 { rig.runQueueOnly(ms: 20) }
        #expect(rig.host.counters.inputLeaseAcksReceived == acks, "no echo for a main thread that may be wedged")
        // Main is back: it takes the lease in and echoes it itself.
        let echoed = await waitUntil(rig.pair) { rig.host.counters.inputLeaseAcksReceived == acks + 1 }
        #expect(echoed)
        #expect(rig.viewer.inputLeaseCounters.leaseAcksSent == sent + 1)
        #expect(rig.viewer.inputLeaseCounters.leaseAcksSentOffMain == offMain, "from main, not the queue")
        rig.end()
    }

    /// Main gets to a click late (busy since a fresh lease arrived on the queue, past when the lease before it aged
    /// out): the click is judged by the lease already in, not the aged one main last took in, so it goes, stamped,
    /// and no "Connection paused" flashes up.
    @Test func w10c_inputIsJudgedByTheNewestLeaseAlreadyIn() async throws {
        let rig = W10Rig("drain")
        try await rig.startAndOpen()
        let maxAge = UInt64(try #require(rig.host.inputLeaseStatus?.maxAgeMs))
        let stamped = rig.viewer.inputLeaseCounters.stamped
        rig.clock.advance(ms: maxAge - 50)
        rig.heartbeat()
        for _ in 0 ..< 10 { rig.runQueueOnly(ms: 20) } // the lease is in; main hasn't run
        rig.clock.advance(ms: 150) // the last lease main took in is past its age limit now; the new one isn't
        let action = rig.viewer.prepareInput(kind: DarkoInputKind.buttonDown, x: 1, y: 1, a: 1, b: 0)
        #expect(!w10IsDrop(action), "stamped with the lease already in")
        #expect(rig.viewer.inputLeaseCounters.stamped == stamped + 1 && !rig.viewer.inputLeasePaused)
        rig.end()
    }

    @Test func w10c_echoWindowIsTwoSecondsOfMainSilence() {
        let alive: UInt64 = 10_000_000
        #expect(DarkoViewerSession.mainAliveWindowUS == 2_000_000)
        #expect(DarkoViewerSession.echoesOffMain(nowUS: alive, mainAliveUS: alive))
        #expect(DarkoViewerSession.echoesOffMain(nowUS: alive + 2_000_000, mainAliveUS: alive))
        #expect(!DarkoViewerSession.echoesOffMain(nowUS: alive + 2_000_001, mainAliveUS: alive))
        #expect(DarkoViewerSession.echoesOffMain(nowUS: alive - 5, mainAliveUS: alive), "a clock read before main's")
    }

    // MARK: No blackout at the first lease

    /// The first picture is slow (the session window made on main while the first lease ages out): no "Connection
    /// paused" before the gate has ever opened, and the gate opens on the next lease and the picture, with no
    /// recovery to time.
    @Test func w10c_firstLeaseOutlivesASlowFirstPicture() async throws {
        let rig = W10Rig("first")
        var pauses: [ViewerInputPauseReason] = []
        rig.viewer.onInputLeasePaused = { pauses.append($0) }
        rig.start(pictureShown: false)
        let first = await waitUntil(rig.pair) { rig.viewer.inputLeaseCounters.leasesReceived == 1 }
        try #require(first)
        let maxAge = try #require(rig.host.inputLeaseStatus?.maxAgeMs)
        rig.clock.advance(ms: UInt64(maxAge) + 300)
        await rig.idle(0.25) // the housekeeping polls the aged lease
        #expect(!rig.viewer.inputLeasePaused && rig.viewer.inputLeasePauseReason == nil && pauses.isEmpty,
                "no pause before the gate has ever opened")
        rig.heartbeat()
        let second = await waitUntil(rig.pair) { rig.viewer.inputLeaseCounters.leasesReceived == 2 }
        #expect(second)
        rig.viewer.pictureReady() // the window is up: its first picture
        let open = await waitUntil(rig.pair) {
            rig.viewer.inputLeaseOpen && rig.host.inputLeaseStatus?.awaitingResync == false
        }
        #expect(open)
        #expect(pauses.isEmpty && rig.viewer.inputLeaseRecovery == nil && rig.viewer.inputLeaseCounters.resyncsSent == 1)
        rig.end()
    }

    // MARK: The generation across a pure capture-scale change

    @Test func w10c_onlyASignalledRescaleOfTheSameScreenKeepsTheGeneration() {
        typealias S = DarkoHostSession
        let full = (width: 2880, height: 1800)
        let screen = S.CaptureSource(displayID: 1, mode: w10Mode(2880, 1800, points: 1440, 900))
        func keeps(_ reason: S.RebuildReason = .viewerScaleDown, capable: Bool = true,
                   before: S.CaptureSource? = screen, now: S.CaptureSource = screen,
                   old: (width: Int, height: Int) = full, new: (width: Int, height: Int)) -> Bool {
            S.keepsInputGeneration(reason: reason, viewerDropsStaleGrid: capable, sourceBefore: before, sourceNow: now,
                                   old: old, new: new)
        }
        #expect(keeps(new: (1440, 900)), "halved")
        #expect(keeps(new: (2160, 1350)), "75 %")
        #expect(keeps(old: (1440, 900), new: full), "back to native")
        #expect(keeps(new: (2160, 1352)), "rounded to even")
        for reason in [S.RebuildReason.sessionCaptureScale, .viewerScaleDown, .autoScaleRung] {
            #expect(keeps(reason, new: (1440, 900)), "\(reason)")
        }
        #expect(!keeps(.other, new: (1440, 900)), "nobody asked")
        #expect(!keeps(capable: false, new: (1440, 900)), "a Viewer without .leaseAcrossRescale")
        #expect(!keeps(new: (1920, 1080)), "another shape")
        #expect(!keeps(new: full), "no change in size")
        #expect(!keeps(old: (0, 0), new: full), "no engine before")
        #expect(!keeps(before: nil, new: (1440, 900)), "nothing known of the last engine's capture")
        var other = screen
        other.displayID = 2
        #expect(!keeps(now: other, new: (1440, 900)), "another display of the same shape")
        other = screen
        other.mode = w10Mode(2560, 1600, points: 1280, 800)
        #expect(!keeps(now: other, new: (1440, 900)), "another mode")
        other = screen
        other.mode = w10Mode(2880, 1800, points: 2880, 1800)
        #expect(!keeps(now: other, new: (1440, 900)), "the same pixels at another point size")
        other = screen
        other.virtualDisplayID = 9
        #expect(!keeps(now: other, new: (1440, 900)), "a virtual display")
        other = screen
        other.windowID = 5
        #expect(!keeps(now: other, new: (1440, 900)), "a window")
    }

    /// A capture-scale request stands for the rebuild it brings only within `scaleRebuildWindowUS`, and only with the
    /// capture showing what it showed when the request was made; the rung's own moves stand for themselves.
    @Test func w10c_aScaleRequestStandsOnlyForItsOwnScreen() {
        typealias S = DarkoHostSession
        let screen = S.CaptureSource(displayID: 1, mode: w10Mode(2880, 1800, points: 1440, 900))
        let t: UInt64 = 50_000_000
        let request = S.ScaleRequest(atUS: t, reason: .viewerScaleDown, source: screen)
        #expect(S.rebuildReason(rungMoved: false, request: request, sourceNow: screen, configuredUS: t + 400_000)
                == .viewerScaleDown)
        #expect(S.rebuildReason(rungMoved: false, request: S.ScaleRequest(atUS: t, reason: .sessionCaptureScale,
                                                                          source: screen),
                                sourceNow: screen, configuredUS: t + S.scaleRebuildWindowUS) == .sessionCaptureScale)
        #expect(S.rebuildReason(rungMoved: true, request: nil, sourceNow: screen, configuredUS: t) == .autoScaleRung)
        #expect(S.rebuildReason(rungMoved: false, request: nil, sourceNow: screen, configuredUS: t) == .other)
        #expect(S.rebuildReason(rungMoved: false, request: request, sourceNow: screen,
                                configuredUS: t + S.scaleRebuildWindowUS + 1) == .other, "lapsed")
        #expect(S.rebuildReason(rungMoved: false, request: request, sourceNow: screen, configuredUS: t - 1) == .other)
        var other = screen
        other.displayID = 2
        #expect(S.rebuildReason(rungMoved: false, request: request, sourceNow: other, configuredUS: t + 1) == .other,
                "made on another display")
        other = screen
        other.mode = w10Mode(2560, 1600, points: 1280, 800)
        #expect(S.rebuildReason(rungMoved: false, request: request, sourceNow: other, configuredUS: t + 1) == .other,
                "made in another mode")
    }

    /// Scale Down re-fits the picture (a RESIZE at scale): the Host rebuilds its engine at the new size, keeps the
    /// generation (the Viewer's gate stays open), and lets go of a held button at the pointer carried into the new
    /// picture. A rebuild of another shape, or one nobody asked for, still starts a new generation.
    @Test func w10c_captureRescaleKeepsTheGeneration() async throws {
        let rig = W10Rig("rescale")
        try await rig.startAndOpen()
        var pauses: [ViewerInputPauseReason] = []
        rig.viewer.onInputLeasePaused = { pauses.append($0) }
        #expect(rig.viewer.sendInput(kind: DarkoInputKind.buttonDown, x: 250, y: 100, a: 1, b: 0))
        #expect(rig.viewer.sendInput(kind: DarkoInputKind.move, x: 254, y: 100, a: 0, b: 0))
        let held = await waitUntil(rig.pair) { rig.host.inputLeaseStatus?.heldButtons == [0] }
        try #require(held)
        let generation = try #require(rig.host.inputLeaseStatus?.generation)
        let invalidated = rig.host.counters.inputGenerationsInvalidated
        let ordered = rig.inputs.releasesAndInvalidations.count

        // The Viewer's RESIZE at scale reaches the Host's engine; the Host rebuilds at half the size.
        rig.resizeRequested(mode: GeometryMode.scale, width: 64, height: 64)
        rig.rebuild(width: 128, height: 128)
        let status = try #require(rig.host.inputLeaseStatus)
        #expect(status.generation == generation && !status.awaitingResync, "the generation stands")
        #expect(Array(rig.inputs.releasesAndInvalidations.dropFirst(ordered)) == ["invalidate", "release 3"],
                "Sol: the old grid's input the Host queued and hasn't posted is dropped first, then the release")
        #expect(rig.host.counters.inputGenerationsKeptAcrossRescale == 1)
        #expect(rig.host.counters.inputGenerationsInvalidated == invalidated)
        #expect(rig.inputs.synthetic == [W10Input(kind: 3, x: 127, y: 50, a: 1, b: 0)],
                "the button let go of at (254, 100) of 256² carried into 128²")
        #expect(status.heldButtons.isEmpty)
        #expect(rig.hostLog.lines.contains(
            "darko: input generation \(generation) kept across a capture-scale change (the Viewer's Scale Down)"))
        await rig.idle(0.1)
        #expect(pauses.isEmpty && rig.viewer.inputLeaseOpen, "no Resyncing on the Viewer")

        // Asked for, but the picture changed shape (not the same screen resampled): a new generation.
        rig.resizeRequested(mode: GeometryMode.scale, width: 64, height: 32)
        rig.rebuild(width: 128, height: 64)
        #expect(rig.host.inputLeaseStatus?.generation == generation &+ 1)
        #expect(rig.host.counters.inputGenerationsInvalidated == invalidated + 1)
        // The same shape at another size, but nobody asked (a resolution change, say): a new generation too.
        rig.rebuild(width: 64, height: 32)
        #expect(rig.host.inputLeaseStatus?.generation == generation &+ 2)
        #expect(rig.host.counters.inputGenerationsInvalidated == invalidated + 2)
        #expect(rig.host.counters.inputGenerationsKeptAcrossRescale == 1)
        rig.end()
    }

    /// Fable: a Viewer from before `.leaseAcrossRescale` (Build 9d, an iOS build from before it) has no grid check and
    /// would send coordinates mapped in the old picture under a kept generation. With it, a pure capture-scale rebuild
    /// starts a new generation, as every rebuild did before Wave 10C.
    /// Live (R7, Studio ↔ Air, 2026-12-07): the Viewer crashed after ~2 minutes, a stack overflow on the controller's
    /// queue in `leaseArrivedOnQueue`. The lease clock, a bare closure as a lock's state, was re-abstracted by every
    /// `withLock`, each read one thunk deeper than the last. Boxed, 25,000 reads (~25 minutes of leases and
    /// housekeeping) on a thread with a dispatch queue's 512 KB stack stay as cheap as the first.
    @MainActor @Test func w10c_theLeaseClockReadsAtConstantDepth() {
        let session = DarkoViewerSession()
        session.leaseClock = { 7 }
        final class Result: @unchecked Sendable {
            var last: UInt64 = 0
            var firstNS: UInt64 = 0, lastNS: UInt64 = 0
        }
        let result = Result()
        let done = DispatchSemaphore(value: 0)
        let thread = Thread {
            let reads = 25_000, window = 1_000
            var t = DispatchTime.now().uptimeNanoseconds
            for i in 0..<reads {
                result.last = session.leaseNowUS()
                if i == window - 1 {
                    result.firstNS = DispatchTime.now().uptimeNanoseconds - t
                } else if i == reads - window - 1 {
                    t = DispatchTime.now().uptimeNanoseconds
                }
            }
            result.lastNS = DispatchTime.now().uptimeNanoseconds - t
            done.signal()
        }
        thread.stackSize = 512 * 1024
        thread.start()
        #expect(done.wait(timeout: .now() + 30) == .success, "25,000 reads finish")
        #expect(result.last == 7, "the clock set on main is the one read")
        #expect(result.lastNS < max(20 * result.firstNS, 5_000_000), "the last thousand reads cost what the first did")
        // Setting it again still reads through, at the same cost.
        session.leaseClock = { 9 }
        #expect(session.leaseNowUS() == 9 && session.leaseClock() == 9)
    }

    /// Sol: the lease across a rescale is offered by default on macOS only; an iOS Viewer (mappers that take a new
    /// grid asynchronously, input without a `gridEpoch`) is a Viewer without the feature (below).
    @Test func w10c_onlyAMacViewerOffersTheLeaseAcrossARescale() {
        #expect(DarkoViewerSession.defaultFeatures(macOS: true) == .all)
        let iOS = DarkoViewerSession.defaultFeatures(macOS: false)
        #expect(!iOS.contains(.leaseAcrossRescale))
        #expect(iOS == DarkoFeatures.all.subtracting(.leaseAcrossRescale), "everything else as before")
        #expect(DarkoViewerSession.defaultFeatures == .all, "these tests run on macOS")
    }

    @Test func w10c_aViewerWithoutTheFeatureGetsANewGenerationAtARescale() async throws {
        let rig = W10Rig("legacy", viewerFeatures: DarkoFeatures.all.subtracting(.leaseAcrossRescale))
        try await rig.startAndOpen()
        #expect(rig.host.activeFeatures.contains(.inputLease))
        #expect(!rig.host.activeFeatures.contains(.leaseAcrossRescale) && rig.host.viewerHello != nil)
        #expect(rig.viewer.sendInput(kind: DarkoInputKind.buttonDown, x: 250, y: 100, a: 1, b: 0))
        let held = await waitUntil(rig.pair) { rig.host.inputLeaseStatus?.heldButtons == [0] }
        try #require(held)
        let generation = try #require(rig.host.inputLeaseStatus?.generation)
        let invalidated = rig.host.counters.inputGenerationsInvalidated

        rig.resizeRequested(mode: GeometryMode.scale, width: 64, height: 64)
        rig.rebuild(width: 128, height: 128)
        let status = try #require(rig.host.inputLeaseStatus)
        #expect(status.generation == generation &+ 1 && status.awaitingResync, "a new generation, as before 10C")
        #expect(rig.host.counters.inputGenerationsInvalidated == invalidated + 1)
        #expect(rig.host.counters.inputGenerationsKeptAcrossRescale == 0)
        #expect(rig.inputs.synthetic == [W10Input(kind: 3, x: 125, y: 50, a: 1, b: 0)] && status.heldButtons.isEmpty,
                "what it held let go of at the remapped pointer")
        rig.end()
    }

    /// Fable, Sol: a capture-scale request stands only for the rebuild it brings, on the screen it was asked on. A
    /// switch to another display of the same shape within its 3 s, a mode switch at the Mac, or a RESIZE of another
    /// mode brings a rebuild that starts a new generation, however much it looks like a rescale.
    @Test func w10c_aScaleRequestNeverStandsForASwitch() async throws {
        let modes = W10DisplayModes()
        modes.set(1, w10Mode(2880, 1800, points: 1440, 900))
        modes.set(2, w10Mode(1920, 1200, points: 1920, 1200)) // the same shape
        let rig = W10Rig("switch", displayMode: modes.lookup)
        try await rig.startAndOpen()
        // Capture shows display 1 (the rig's first engine came before the Host said so: an engine of display 1 now).
        rig.host.captureTargetChanged(windowID: 0, sharedDisplayID: 1, virtualDisplayID: nil)
        await rig.idle(0.05)
        rig.rebuild(width: 256, height: 256)
        var invalidated = rig.host.counters.inputGenerationsInvalidated

        // The control: a Scale Down on display 1, alone, keeps the generation.
        rig.resizeRequested(mode: GeometryMode.scale, width: 64, height: 64)
        #expect(rig.host.scaleRequestStanding?.reason == .viewerScaleDown)
        #expect(rig.host.scaleRequestStanding?.source.mode == w10Mode(2880, 1800, points: 1440, 900))
        rig.rebuild(width: 128, height: 128)
        #expect(rig.host.counters.inputGenerationsKeptAcrossRescale == 1)
        #expect(rig.host.counters.inputGenerationsInvalidated == invalidated)

        // A Scale Down, then a switch to display 2 (the same shape) within the 3 s: the switch drops the request,
        // and the rebuild (to a picture of the same shape) starts a new generation.
        rig.resizeRequested(mode: GeometryMode.scale, width: 128, height: 128)
        rig.clock.advance(ms: 200)
        rig.host.captureTargetChanged(windowID: 0, sharedDisplayID: 2, virtualDisplayID: nil)
        #expect(rig.host.scaleRequestStanding == nil, "a display switch drops the request")
        await rig.idle(0.05) // the display switch's own new generation
        #expect(rig.host.counters.inputGenerationsInvalidated == invalidated + 1)
        rig.rebuild(width: 256, height: 256)
        #expect(rig.host.counters.inputGenerationsInvalidated == invalidated + 2, "the rebuild starts one too")
        #expect(rig.host.counters.inputGenerationsKeptAcrossRescale == 1)
        invalidated += 2

        // A Scale Down, then the display's mode switched at the Mac (no capture-target change): a new generation.
        rig.resizeRequested(mode: GeometryMode.scale, width: 64, height: 64)
        modes.set(2, w10Mode(2560, 1600, points: 1280, 800))
        rig.rebuild(width: 128, height: 128)
        #expect(rig.host.counters.inputGenerationsInvalidated == invalidated + 1, "a mode switch")
        #expect(rig.host.counters.inputGenerationsKeptAcrossRescale == 1)

        // A Scale Down, then a RESIZE of another mode (Client Resolution: a mode switch of the Host's own): dropped.
        rig.resizeRequested(mode: GeometryMode.scale, width: 128, height: 128)
        #expect(rig.host.scaleRequestStanding != nil)
        rig.resizeRequested(mode: GeometryMode.clientResolution, width: 128, height: 128)
        #expect(rig.host.scaleRequestStanding == nil, "another mode's RESIZE drops the request")
        rig.rebuild(width: 256, height: 256)
        #expect(rig.host.counters.inputGenerationsInvalidated == invalidated + 2)
        #expect(rig.host.counters.inputGenerationsKeptAcrossRescale == 1)
        rig.end()
    }

    /// The auto-scale rung keeps the generation coming down and back up to exactly the size it halved; a picture
    /// larger than that is something else (Sol: an exact `rungFull` match).
    @Test func w10c_theRungKeepsTheGenerationOnlyBackToItsOwnSize() async throws {
        let rig = W10Rig("rung")
        try await rig.startAndOpen()
        rig.rebuild(width: 1920, height: 1200)
        let invalidated = rig.host.counters.inputGenerationsInvalidated
        #expect(rig.host.allowsAutoScale())
        rig.rebuild(width: 960, height: 600)
        #expect(rig.host.counters.inputGenerationsKeptAcrossRescale == 1, "halved by the rung")
        rig.rebuild(width: 1920, height: 1200)
        #expect(rig.host.counters.inputGenerationsKeptAcrossRescale == 2, "back to the size it halved")
        #expect(rig.host.allowsAutoScale())
        rig.rebuild(width: 960, height: 600)
        #expect(rig.host.counters.inputGenerationsKeptAcrossRescale == 3)
        rig.rebuild(width: 2880, height: 1800) // the same shape, larger than the rung's own size
        #expect(rig.host.counters.inputGenerationsKeptAcrossRescale == 3)
        #expect(rig.host.counters.inputGenerationsInvalidated == invalidated + 1, "not the rung's way back")
        rig.end()
    }

    /// Sol's race, end to end: input mapped on main in the grid main knows, while the Host's rescale and its HELLO are
    /// already on the engine queue ahead of it; the HELLO installs the new grid and answers HELLO_OK (the Host admits
    /// input from there, the generation kept); then the input's own block runs. A move and a press mapped in the old
    /// grid go no further. The release of a button held from before the change goes, and the Host, which let go of
    /// that button at the rescale, refuses it as an orphan: nothing stays down on the Mac.
    @Test func w10c_inputMappedBeforeAQueuedHelloNeverReachesTheMac() async throws {
        let rig = W10Rig("epoch")
        try await rig.startAndOpen()
        let first = rig.viewerGridEpoch
        #expect(rig.viewer.sendInput(kind: DarkoInputKind.buttonDown, x: 250, y: 100, a: 1, b: 0, gridEpoch: first))
        let held = await waitUntil(rig.pair) { rig.host.inputLeaseStatus?.heldButtons == [0] }
        try #require(held)
        let generation = try #require(rig.host.inputLeaseStatus?.generation)
        let real = rig.inputs.real
        let dropped = rig.viewer.inputLeaseCounters.droppedForLeftGridOnQueue

        // The engine queue is busy; the rescale and its HELLO are ahead of what main maps now.
        let hold = DispatchSemaphore(value: 0)
        rig.queue.async { hold.wait() }
        rig.enqueueRescaleInSession(width: 128, height: 128)
        #expect(rig.viewer.sendInput(kind: DarkoInputKind.move, x: 100, y: 60, a: 0, b: 0, gridEpoch: first))
        #expect(rig.viewer.sendInput(kind: DarkoInputKind.buttonDown, x: 100, y: 60, a: 1, b: 1, gridEpoch: first))
        #expect(rig.viewer.sendInput(kind: DarkoInputKind.buttonUp, x: 250, y: 100, a: 1, b: 0, gridEpoch: first))
        rig.enqueueLinkTime(ms: 20)
        hold.signal()
        rig.runQueueOnly(ms: 0)

        #expect(rig.viewerGridEpoch == first + 1, "the HELLO installed the new grid ahead of the inputs")
        #expect(rig.viewer.inputLeaseCounters.droppedForLeftGridOnQueue == dropped + 2, "the move and the press")
        let status = try #require(rig.host.inputLeaseStatus)
        #expect(status.generation == generation && !status.awaitingResync, "the generation kept")
        #expect(rig.host.counters.inputGenerationsKeptAcrossRescale == 1)
        #expect(rig.inputs.real == real, "nothing mapped in the old grid reached the Mac")
        #expect(rig.inputs.synthetic == [W10Input(kind: 3, x: 125, y: 50, a: 1, b: 0)], "let go of once, at the change")
        #expect(rig.host.inputDropReasons[.orphanRelease] == 1, "the Viewer's own release, refused")
        #expect(status.heldButtons.isEmpty)

        // Mapped in the new grid, input goes: the gate stayed open.
        let second = rig.viewerGridEpoch
        #expect(rig.viewer.sendInput(kind: DarkoInputKind.buttonDown, x: 60, y: 40, a: 1, b: 0, gridEpoch: second))
        #expect(rig.viewer.sendInput(kind: DarkoInputKind.buttonUp, x: 60, y: 40, a: 1, b: 0, gridEpoch: second))
        let went = await waitUntil(rig.pair) { rig.inputs.real.count == real.count + 2 }
        #expect(went && rig.inputs.real.suffix(2) == [W10Input(kind: 2, x: 60, y: 40, a: 1, b: 0),
                                                      W10Input(kind: 3, x: 60, y: 40, a: 1, b: 0)])
        // Every press on the Mac came up.
        let all = rig.inputs.real + rig.inputs.synthetic
        #expect(all.filter { $0.kind == 2 }.count == all.filter { $0.kind == 3 }.count)
        #expect(rig.host.inputLeaseStatus?.heldButtons.isEmpty == true)
        rig.end()
    }

    // MARK: The held-input watchdog with main stale

    /// Sol: the Viewer's main actor is wedged while a button is held. The controller's queue echoes leases for main
    /// only while main showed it was alive within `mainAliveWindowUS` (2 s); past that the echoes stop, and the Host's
    /// held-input watchdog lets go of the button once the echoes have been missing for its held-input limit: after
    /// the 2 s grace plus that limit, not before, and exactly once.
    @Test func w10c_aHeldButtonIsLetGoOfOnceAfterMainGoesStale() async throws {
        let rig = W10Rig("stale-held")
        try await rig.startAndOpen()
        #expect(rig.viewer.sendInput(kind: DarkoInputKind.buttonDown, x: 40, y: 40, a: 1, b: 0))
        let held = await waitUntil(rig.pair) { rig.host.inputLeaseStatus?.heldButtons == [0] }
        try #require(held)
        let limitMS = UInt64(try #require(rig.host.inputLeaseStatus?.heldInputMaxAgeMs))
        let graceMS = DarkoViewerSession.mainAliveWindowUS / 1000
        let heartbeatMS = UInt64(HostInputLeaseGate.defaultHeartbeatMs)
        let acks = rig.host.counters.inputLeaseAcksReceived

        // From here main runs nothing: no housekeeping, no hop. The leases go on, a heartbeat apart.
        var releasedAtMS: UInt64?
        var elapsedMS: UInt64 = 0
        while elapsedMS < graceMS + limitMS + 2_000 {
            rig.clock.advance(ms: heartbeatMS)
            elapsedMS += heartbeatMS
            rig.heartbeat()
            rig.runQueueOnly(ms: 3)
            if releasedAtMS == nil, !rig.inputs.synthetic.isEmpty { releasedAtMS = elapsedMS }
        }
        let releasedAt = try #require(releasedAtMS, "the Host let go of the button")
        #expect(releasedAt > graceMS + limitMS, "not before the grace and the limit (\(releasedAt) ms)")
        #expect(releasedAt <= graceMS + limitMS + heartbeatMS, "at the first heartbeat past them (\(releasedAt) ms)")
        #expect(rig.host.counters.inputLeaseAcksReceived == acks + Int(graceMS / heartbeatMS),
                "echoed off main for the 2 s grace only")
        #expect(rig.inputs.synthetic == [W10Input(kind: 3, x: 40, y: 40, a: 1, b: 0)], "once")
        #expect(rig.host.counters.heldInputDeadlinesExpired == 1)
        #expect(rig.host.inputLeaseStatus?.heldButtons.isEmpty == true)
        // Main is back: it takes the backlog in and echoes it late; nothing more is let go of.
        await rig.idle(0.3)
        #expect(rig.inputs.synthetic.count == 1 && rig.host.counters.heldInputDeadlinesExpired == 1)
        #expect(rig.hostLog.lines.filter { $0.contains("held input, Viewer silent past") }.count == 1)
        rig.end()
    }

    // MARK: The lossless-keyframe poll

    @Test func w10c_keyframePollArmsOnlyForStockStrict() {
        typealias V = DarkoViewerSession
        #expect(V.armsKeyframePoll(hostSupportsDarko: false, dialedMode: .strictLossless))
        #expect(!V.armsKeyframePoll(hostSupportsDarko: false, dialedMode: .hybridAuto))
        #expect(!V.armsKeyframePoll(hostSupportsDarko: false, dialedMode: .compressed))
        #expect(!V.armsKeyframePoll(hostSupportsDarko: true, dialedMode: .strictLossless))
        #expect(!V.armsKeyframePoll(hostSupportsDarko: true, dialedMode: .hybridAuto))
    }

    /// A darko Host's Hybrid session never starts the poll (it ran at 40 Hz for the whole session); a stock Host
    /// dialed in Hybrid neither; a stock Host dialed in Strict Lossless runs it until its first lossless keyframe.
    @Test func w10c_keyframePollRunsOnlyWhereThePictureWaitsForIt() async {
        // A darko Host, Hybrid.
        let darko = W10Rig("poll-darko")
        darko.start()
        let hello = await waitUntil(darko.pair) { darko.viewer.hostCapsKnown && darko.viewer.hostSupportsDarko }
        #expect(hello)
        #expect(!darko.viewer.keyframePollRunning)
        darko.end()

        // A stock Host, Hybrid.
        let queue = DispatchQueue(label: "test.engine.w10c.poll")
        let hybrid = DarkoViewerSession(fidelityMode: .hybridAuto, audioEnabled: false, playback: RecordingPlayback())
        let stockHybrid = queue.sync { DarkoPair(queue: queue, width: 128, height: 128, video: false) }
        hybrid.attach(engine: stockHybrid.viewer, queue: queue)
        queue.sync { stockHybrid.start() }
        await drainMain()
        #expect(hybrid.hostCapsKnown && !hybrid.hostSupportsDarko)
        #expect(!hybrid.keyframePollRunning)
        hybrid.detach()

        // A stock Host, Strict Lossless: until the first lossless keyframe.
        let strict = DarkoViewerSession(fidelityMode: .strictLossless, audioEnabled: false,
                                        playback: RecordingPlayback())
        let decoders = strict.videoDecoders(base: DarkoPair.mockDecoders, knownStockHost: true)
        let stockStrict = queue.sync {
            DarkoPair(queue: queue, width: 320, height: 240, video: true, viewerDecoders: decoders)
        }
        strict.attach(engine: stockStrict.viewer, queue: queue)
        queue.sync { stockStrict.start() }
        await drainMain()
        #expect(strict.hostCapsKnown && strict.shouldHidePictureUntilExactKeyframe)
        #expect(strict.keyframePollRunning, "the picture waits for the keyframe")
        queue.sync {
            stockStrict.frame.fillGradient()
            stockStrict.encodeFrame()
        }
        let revealed = await waitUntil(stockStrict) { strict.keyframeAppliedSinceHello }
        #expect(revealed && !strict.keyframePollRunning, "stopped once the keyframe applied")
        strict.detach()
    }

    /// Nothing waits for the keyframe once its grace has run out: a stock Host that never sends one doesn't keep
    /// the poll going for the rest of the session.
    @Test func w10c_keyframePollStopsWhenTheWaitIsOver() async {
        let queue = DispatchQueue(label: "test.engine.w10c.grace")
        let viewer = DarkoViewerSession(fidelityMode: .strictLossless, audioEnabled: false,
                                        playback: RecordingPlayback())
        viewer.strictKeyframeGraceSeconds = 0.2
        let decoders = viewer.videoDecoders(base: DarkoPair.mockDecoders, knownStockHost: true)
        let pair = queue.sync { DarkoPair(queue: queue, width: 320, height: 240, video: true, viewerDecoders: decoders) }
        viewer.attach(engine: pair.viewer, queue: queue)
        queue.sync { pair.start() }
        await drainMain()
        #expect(viewer.keyframePollRunning)
        let shown = await waitUntil(pair, timeout: 3) { viewer.keyframeWaitTimedOut }
        #expect(shown && !viewer.keyframePollRunning && !viewer.keyframeAppliedSinceHello)
        viewer.detach()
    }
}

// MARK: - Rig

/// A Host session and a Viewer session on one in-memory pair, the lease on a shared virtual clock (its heartbeat by
/// hand), what reached the Mac recorded (as the M2 tests' rig).
@MainActor
private final class W10Rig {
    let queue: DispatchQueue
    let pair: DarkoPair
    let stream: TestDarkoStream
    let host: DarkoHostSession
    let viewer: DarkoViewerSession
    let clock: LeaseClock
    let inputs = W10InputLog()
    let hostLog = W10Lines()

    /// `viewerFeatures`: what the Viewer offers (`.all`). `displayMode`: the Host's display modes (none known).
    init(_ label: String, viewerFeatures: DarkoFeatures = .all,
         displayMode: DarkoHostSession.DisplayModeLookup? = { _ in nil }) {
        let queue = DispatchQueue(label: "test.engine.w10c.\(label)")
        let clock = LeaseClock()
        let viewer = DarkoViewerSession(fidelityMode: .hybridAuto, audioEnabled: false, features: viewerFeatures,
                                        playback: RecordingPlayback())
        viewer.leaseClock = { clock.nowUS }
        let stream = TestDarkoStream(forward: { [weak viewer] data in
            viewer?.receiveDarkoStream(data, arrivalUS: HostClock.nowUS)
        }, bulkForward: { [weak viewer] data in
            viewer?.receiveDarkoBulkStream(data)
        })
        var options = DarkoHostSession.Options.forTests
        options.inputLeaseAutoHeartbeat = false
        let pair = queue.sync { DarkoPair(queue: queue, width: 256, height: 256, video: false) }
        let host = DarkoHostSession(encodeQueue: queue, options: options, clock: { clock.nowUS },
                                    screenRecordingAllowed: { true }, displayMode: displayMode)
        host.sessionBegan(darkoStream: stream, peer: DarkoPeer())
        self.queue = queue
        self.pair = pair
        self.stream = stream
        self.host = host
        self.viewer = viewer
        self.clock = clock
        let hostLog = hostLog
        host.onLog = { hostLog.append($0) }
        configureHost(on: pair)
        viewer.attach(engine: pair.viewer, queue: queue)
    }

    private func configureHost(on pair: DarkoPair) {
        let host = host, stream = stream, inputs = inputs
        queue.sync { Self.configure(pair.host, host: host, stream: stream, inputs: inputs) }
    }

    /// The Host app's `configure` for one engine (engine queue): what reaches the Mac recorded.
    nonisolated private static func configure(_ engine: HostEngine, host: DarkoHostSession, stream: TestDarkoStream,
                                               inputs: W10InputLog) {
        engine.onInput = { kind, x, y, a, b in inputs.append(W10Input(kind: kind, x: x, y: y, a: a, b: b)) }
        host.configure(engine: engine, darkoStream: stream,
                       injectSyntheticRelease: { kind, x, y, a, b in
                           inputs.appendSynthetic(W10Input(kind: Int(kind), x: Int(x), y: Int(y), a: Int(a), b: Int(b)))
                       },
                       invalidateQueuedInput: { inputs.noteQueuedInputInvalidated() }) { _ in }
    }

    /// The engine queue's own `ViewerEngine.gridEpoch`: the grid the Viewer's engine has now.
    var viewerGridEpoch: UInt64 {
        let pair = pair
        return queue.sync { pair.viewer.gridEpoch }
    }

    /// A Scale Down rescale on the live link, as one block on the engine queue (queued, not waited for): the Viewer's
    /// RESIZE at scale reaching the Host's engine, the Host's rebuild at `width` × `height` on the same link (its
    /// `configure`, then its HELLO), and the link's time for the Viewer to take the HELLO in and answer HELLO_OK.
    func enqueueRescaleInSession(width: Int, height: Int) {
        let pair = pair, host = host, stream = stream, inputs = inputs
        queue.async {
            pair.host.onResizeRequested?(Int(GeometryMode.scale), width / 2, height / 2, 2)
            pair.rebuildHost(width: width, height: height) { engine in
                Self.configure(engine, host: host, stream: stream, inputs: inputs)
            }
            pair.run(forMS: 5)
        }
    }

    /// The link's time, as one block on the engine queue (queued, not waited for).
    func enqueueLinkTime(ms: Int) {
        let pair = pair
        queue.async { pair.run(forMS: ms) }
    }

    /// The handshake; then (`pictureShown`) the headless Viewer's first picture of the grid.
    func start(pictureShown: Bool = true) {
        let pair = pair
        queue.sync { pair.start() }
        if pictureShown { viewer.pictureReady() }
    }

    /// Starts, and opens the lease gate: the first lease, a second (the unchanged desktop's checkpoint), the resync
    /// and its ack.
    func startAndOpen() async throws {
        start()
        let viewer = viewer, host = host
        let first = await waitUntil(pair) { viewer.inputLeaseCounters.leasesReceived >= 1 }
        try #require(first, "INPUT_LEASE after EXT_HELLO")
        heartbeat()
        let open = await waitUntil(pair) { viewer.inputLeaseOpen && host.inputLeaseStatus?.awaitingResync == false }
        try #require(open, "the lease gate open")
    }

    func heartbeat() {
        let host = host
        queue.sync { host.heartbeatInputLease() }
    }

    /// The pair's virtual time, on its queue only: nothing on main runs.
    func runQueueOnly(ms: Int) {
        let pair = pair
        queue.sync { pair.run(forMS: ms) }
    }

    /// A RESIZE as the Host's engine hands it to the Host app (the session sees it first).
    func resizeRequested(mode: UInt8, width: Int, height: Int) {
        let engine = pair.host
        queue.sync { engine.onResizeRequested?(Int(mode), width, height, 2) }
    }

    /// The Host's in-session rebuild: a new engine on the same connection (`configure` again).
    func rebuild(width: Int, height: Int) {
        let queue = queue
        let rebuilt = queue.sync { DarkoPair(queue: queue, width: width, height: height, video: false) }
        configureHost(on: rebuilt)
    }

    func idle(_ seconds: Double) async {
        _ = await waitUntil(pair, timeout: seconds) { false }
    }

    func end() {
        viewer.detach()
        host.sessionEnded()
    }
}

private func w10IsDrop(_ action: ViewerController.PreparedInputAction) -> Bool {
    if case .drop = action { true } else { false }
}

private func w10Mode(_ pixelWidth: Int, _ pixelHeight: Int, points width: Int, _ height: Int)
    -> DarkoHostSession.DisplayMode {
    DarkoHostSession.DisplayMode(pixelWidth: pixelWidth, pixelHeight: pixelHeight, width: width, height: height)
}

/// The Host's displays' modes, as a test sets them (a mode switch at the Mac).
private final class W10DisplayModes: Sendable {
    private let modes = OSAllocatedUnfairLock<[CGDirectDisplayID: DarkoHostSession.DisplayMode]>(initialState: [:])

    func set(_ display: CGDirectDisplayID, _ mode: DarkoHostSession.DisplayMode) { modes.withLock { $0[display] = mode } }
    var lookup: DarkoHostSession.DisplayModeLookup { { [modes] display in modes.withLock { $0[display] } } }
}

private struct W10Input: Equatable, Sendable {
    var kind: Int
    var x: Int
    var y: Int
    var a: Int
    var b: Int
}

/// What reached the Mac (engine queue): the engine's own input, and the session's synthetic releases.
private final class W10InputLog: Sendable {
    private let log = OSAllocatedUnfairLock<(real: [W10Input], synthetic: [W10Input], order: [String])>(
        initialState: ([], [], []))

    func append(_ input: W10Input) { log.withLock { $0.real.append(input) } }
    func appendSynthetic(_ input: W10Input) {
        log.withLock {
            $0.synthetic.append(input)
            $0.order.append("release \(input.kind)")
        }
    }
    /// The session told the Host to drop the input it queued (`invalidateQueuedInput`).
    func noteQueuedInputInvalidated() { log.withLock { $0.order.append("invalidate") } }
    var real: [W10Input] { log.withLock { $0.real } }
    var synthetic: [W10Input] { log.withLock { $0.synthetic } }
    /// "release <kind>" and "invalidate", in order.
    var releasesAndInvalidations: [String] { log.withLock { $0.order } }
}

private final class W10Lines: Sendable {
    private let store = OSAllocatedUnfairLock<[String]>(initialState: [])

    func append(_ line: String) { store.withLock { $0.append(line) } }
    var lines: [String] { store.withLock { $0 } }
}
