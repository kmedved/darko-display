import CoreGraphics
import Foundation
import os
import Testing
import GlassActCore
import GlassActTransport
import GlassActWire
import DarkoCore
@testable import DarkoHostEngine
@testable import DarkoViewerEngine

// The input lease off the main actor (each lease taken in and echoed on the engine queue at its arrival, while main is
// alive), and no blackout at the first lease or at a pure capture-scale change.

extension DarkoEngineTests {
    // MARK: The echo at arrival, and its watchdog

    /// Main is busy (a session window being made, a menu open): a lease is still echoed the moment it arrives, from
    /// the controller's queue, and main takes it in later without echoing it twice.
    @Test func w10c_leaseIsEchoedAtArrivalWhileMainIsBusy() async throws {
        let rig = Rig("echo")
        try await rig.startAndOpen()
        let acks = rig.toHost(DarkoInputLeaseAck.sub)
        let received = rig.viewer.inputLeaseCounters.leasesReceived
        rig.heartbeat()
        // Only the engines' queue runs: main does nothing until this loop ends.
        for _ in 0 ..< 50 where rig.toHost(DarkoInputLeaseAck.sub) == acks { rig.runQueueOnly(ms: 20) }
        #expect(rig.toHost(DarkoInputLeaseAck.sub) == acks + 1, "echoed at arrival, without main")
        #expect(rig.viewer.inputLeaseCounters.leasesReceived == received, "main hasn't taken it in yet")
        // Main catches up: the gate has it, at its arrival; no second echo.
        await rig.idle(0.2)
        #expect(rig.viewer.inputLeaseCounters.leasesReceived == received + 1)
        #expect(rig.toHost(DarkoInputLeaseAck.sub) == acks + 1)
        #expect(rig.host.inputLeaseStatus?.lastViewerEchoUS == rig.clock.nowUS)
        #expect(rig.viewer.inputLeaseOpen)
        rig.end()
    }

    /// Main quiet past `mainAliveWindowUS` (a wedged UI): the queue echoes nothing, so the Host's held-input watchdog
    /// can let go of what it holds; main echoes as it takes the lease in once it is back.
    @Test func w10c_staleMainLeavesTheEchoToMain() async throws {
        let rig = Rig("watchdog")
        try await rig.startAndOpen()
        let acks = rig.toHost(DarkoInputLeaseAck.sub)
        // Main last showed it was alive 2.5 s ago by the lease clock; nothing on main runs before the lease arrives.
        rig.clock.advance(ms: 2_500)
        rig.heartbeat()
        for _ in 0 ..< 30 { rig.runQueueOnly(ms: 20) }
        #expect(rig.toHost(DarkoInputLeaseAck.sub) == acks, "no echo for a main thread that may be wedged")
        // Main is back: it takes the lease in and echoes it itself.
        #expect(await rig.until { rig.toHost(DarkoInputLeaseAck.sub) == acks + 1 })
        rig.end()
    }

    /// Main gets to a click late (busy since a fresh lease arrived on the queue, past when the lease before it aged
    /// out): the click is judged by the lease already in, not the aged one main last took in, so it goes, stamped,
    /// and no "Connection paused" flashes up.
    @Test func w10c_inputIsJudgedByTheNewestLeaseAlreadyIn() async throws {
        let rig = Rig("drain")
        try await rig.startAndOpen()
        let maxAge = UInt64(try #require(rig.host.inputLeaseStatus?.maxAgeMs))
        rig.clock.advance(ms: maxAge - 50)
        rig.heartbeat()
        for _ in 0 ..< 10 { rig.runQueueOnly(ms: 20) } // the lease is in; main hasn't run
        rig.clock.advance(ms: 150) // the last lease main took in is past its age limit now; the new one isn't
        #expect(rig.send(DarkoInputKind.buttonDown, x: 1, y: 1, a: 1), "stamped with the lease already in")
        #expect(!rig.viewer.inputLeasePaused)
        rig.end()
    }

    // MARK: No blackout at the first lease

    /// The first picture is slow (the session window made on main while the first lease ages out): no "Connection
    /// paused" before the gate has ever opened, and the gate opens on the next lease and the picture, with no
    /// recovery to time.
    @Test func w10c_firstLeaseOutlivesASlowFirstPicture() async throws {
        let rig = Rig("first")
        rig.start(pictureShown: false)
        try #require(await rig.until { rig.viewer.inputLeaseCounters.leasesReceived == 1 })
        let maxAge = try #require(rig.host.inputLeaseStatus?.maxAgeMs)
        rig.clock.advance(ms: UInt64(maxAge) + 300)
        await rig.idle(0.25) // the housekeeping polls the aged lease
        #expect(!rig.viewer.inputLeasePaused && rig.viewer.inputLeasePauseReason == nil && rig.pauses.isEmpty,
                "no pause before the gate has ever opened")
        rig.heartbeat()
        #expect(await rig.until { rig.viewer.inputLeaseCounters.leasesReceived == 2 })
        rig.viewer.pictureReady() // the window is up: its first picture
        #expect(await rig.until { rig.isOpen })
        #expect(rig.pauses.isEmpty && rig.viewer.inputLeaseRecovery == nil && rig.viewer.inputLeaseCounters.resyncsSent == 1)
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
        let rig = Rig("rescale")
        try await rig.startAndOpen()
        #expect(rig.send(DarkoInputKind.buttonDown, x: 250, y: 100, a: 1))
        #expect(rig.send(DarkoInputKind.move, x: 254, y: 100))
        try #require(await rig.until { rig.host.inputLeaseStatus?.heldButtons == [0] })
        let generation = try #require(rig.host.inputLeaseStatus?.generation)

        // The Viewer's RESIZE at scale reaches the Host's engine; the Host rebuilds at half the size.
        rig.resizeRequested(mode: GeometryMode.scale, width: 64, height: 64)
        rig.rebuild(width: 128, height: 128)
        let status = try #require(rig.host.inputLeaseStatus)
        #expect(status.generation == generation && !status.awaitingResync, "the generation stands")
        #expect(rig.synthetic == [TestInput(kind: 3, x: 127, y: 50, a: 1, b: 0)],
                "the button let go of at (254, 100) of 256² carried into 128²")
        #expect(status.heldButtons.isEmpty)
        #expect(rig.hostLog.all.contains(
            "darko: input generation \(generation) kept across a capture-scale change (the Viewer's Scale Down)"))
        await rig.idle(0.1)
        #expect(rig.pauses.isEmpty && rig.viewer.inputLeaseOpen, "no Resyncing on the Viewer")

        // Asked for, but the picture changed shape (not the same screen resampled): a new generation.
        rig.resizeRequested(mode: GeometryMode.scale, width: 64, height: 32)
        rig.rebuild(width: 128, height: 64)
        #expect(rig.host.inputLeaseStatus?.generation == generation &+ 1)
        // The same shape at another size, but nobody asked (a resolution change, say): a new generation too.
        rig.rebuild(width: 64, height: 32)
        #expect(rig.host.inputLeaseStatus?.generation == generation &+ 2)
        rig.end()
    }

    /// The lease across a rescale is offered by default on macOS only; an iOS Viewer (mappers that take a new grid
    /// asynchronously, input without a `gridEpoch`) is a Viewer without the feature (below).
    @Test func w10c_onlyAMacViewerOffersTheLeaseAcrossARescale() {
        #expect(DarkoViewerSession.defaultFeatures(macOS: true) == DarkoFeatures.all.subtracting([.fileDrop, .fileFetch]))
        let iOS = DarkoViewerSession.defaultFeatures(macOS: false)
        #expect(!iOS.contains(.leaseAcrossRescale))
        #expect(iOS == DarkoFeatures.all.subtracting(.leaseAcrossRescale).union(.pausesInputLease))
        #expect(DarkoViewerSession.defaultFeatures == DarkoViewerSession.defaultFeatures(macOS: true))
    }

    /// A Viewer without `.leaseAcrossRescale` has no grid check and would send coordinates mapped in the old picture
    /// under a kept generation: a pure capture-scale rebuild starts a new one, as every other rebuild does.
    @Test func w10c_aViewerWithoutTheFeatureGetsANewGenerationAtARescale() async throws {
        let rig = Rig("legacy", viewerFeatures: DarkoFeatures.all.subtracting(.leaseAcrossRescale))
        try await rig.startAndOpen()
        #expect(rig.host.activeFeatures.contains(.inputLease))
        #expect(!rig.host.activeFeatures.contains(.leaseAcrossRescale) && rig.host.viewerHello != nil)
        #expect(rig.send(DarkoInputKind.buttonDown, x: 250, y: 100, a: 1))
        try #require(await rig.until { rig.host.inputLeaseStatus?.heldButtons == [0] })
        let generation = try #require(rig.host.inputLeaseStatus?.generation)

        rig.resizeRequested(mode: GeometryMode.scale, width: 64, height: 64)
        rig.rebuild(width: 128, height: 128)
        let status = try #require(rig.host.inputLeaseStatus)
        #expect(status.generation == generation &+ 1 && status.awaitingResync, "a new generation")
        #expect(rig.synthetic == [TestInput(kind: 3, x: 125, y: 50, a: 1, b: 0)] && status.heldButtons.isEmpty,
                "what it held let go of at the remapped pointer")
        rig.end()
    }

    /// A capture-scale request stands only for the rebuild it brings, on the screen it was asked on. A switch to
    /// another display of the same shape within its 3 s, a mode switch at the Mac, or a RESIZE of another mode brings a
    /// rebuild that starts a new generation, however much it looks like a rescale.
    @Test func w10c_aScaleRequestNeverStandsForASwitch() async throws {
        let modes = OSAllocatedUnfairLock(initialState: [
            CGDirectDisplayID(1): w10Mode(2880, 1800, points: 1440, 900),
            2: w10Mode(1920, 1200, points: 1920, 1200), // the same shape
        ])
        let rig = Rig("switch", displayMode: { display in modes.withLock { $0[display] } })
        try await rig.startAndOpen()
        // Capture shows display 1 (the rig's first engine came before the Host said so: an engine of display 1 now).
        rig.host.captureTargetChanged(windowID: 0, sharedDisplayID: 1, virtualDisplayID: nil)
        await rig.idle(0.05)
        rig.rebuild(width: 256, height: 256)
        var generation = try #require(rig.host.inputLeaseStatus?.generation)

        // The control: a Scale Down on display 1, alone, keeps the generation.
        rig.resizeRequested(mode: GeometryMode.scale, width: 64, height: 64)
        #expect(rig.host.scaleRequestStanding?.reason == .viewerScaleDown)
        #expect(rig.host.scaleRequestStanding?.source.mode == w10Mode(2880, 1800, points: 1440, 900))
        rig.rebuild(width: 128, height: 128)
        #expect(rig.host.inputLeaseStatus?.generation == generation)

        // A Scale Down, then a switch to display 2 (the same shape) within the 3 s: the switch drops the request,
        // and the rebuild (to a picture of the same shape) starts a new generation.
        rig.resizeRequested(mode: GeometryMode.scale, width: 128, height: 128)
        rig.clock.advance(ms: 200)
        rig.host.captureTargetChanged(windowID: 0, sharedDisplayID: 2, virtualDisplayID: nil)
        #expect(rig.host.scaleRequestStanding == nil, "a display switch drops the request")
        await rig.idle(0.05) // the display switch's own new generation
        #expect(rig.host.inputLeaseStatus?.generation == generation + 1)
        rig.rebuild(width: 256, height: 256)
        #expect(rig.host.inputLeaseStatus?.generation == generation + 2, "the rebuild starts one too")
        generation += 2

        // A Scale Down, then the display's mode switched at the Mac (no capture-target change): a new generation.
        rig.resizeRequested(mode: GeometryMode.scale, width: 64, height: 64)
        modes.withLock { $0[2] = w10Mode(2560, 1600, points: 1280, 800) }
        rig.rebuild(width: 128, height: 128)
        #expect(rig.host.inputLeaseStatus?.generation == generation + 1, "a mode switch")

        // A Scale Down, then a RESIZE of another mode (Client Resolution: a mode switch of the Host's own): dropped.
        rig.resizeRequested(mode: GeometryMode.scale, width: 128, height: 128)
        #expect(rig.host.scaleRequestStanding != nil)
        rig.resizeRequested(mode: GeometryMode.clientResolution, width: 128, height: 128)
        #expect(rig.host.scaleRequestStanding == nil, "another mode's RESIZE drops the request")
        rig.rebuild(width: 256, height: 256)
        #expect(rig.host.inputLeaseStatus?.generation == generation + 2)
        rig.end()
    }

    /// The auto-scale rung keeps the generation coming down and back up to exactly the size it halved; a picture
    /// larger than that is something else.
    @Test func w10c_theRungKeepsTheGenerationOnlyBackToItsOwnSize() async throws {
        let rig = Rig("rung")
        try await rig.startAndOpen()
        rig.rebuild(width: 1920, height: 1200)
        let generation = try #require(rig.host.inputLeaseStatus?.generation)
        #expect(rig.host.allowsAutoScale())
        rig.rebuild(width: 960, height: 600)
        #expect(rig.host.inputLeaseStatus?.generation == generation, "halved by the rung")
        rig.rebuild(width: 1920, height: 1200)
        #expect(rig.host.inputLeaseStatus?.generation == generation, "back to the size it halved")
        #expect(rig.host.allowsAutoScale())
        rig.rebuild(width: 960, height: 600)
        #expect(rig.host.inputLeaseStatus?.generation == generation)
        rig.rebuild(width: 2880, height: 1800) // the same shape, larger than the rung's own size
        #expect(rig.host.inputLeaseStatus?.generation == generation + 1, "not the rung's way back")
        rig.end()
    }

    // MARK: The held-input watchdog with main stale

    /// The Viewer's main actor is wedged while a button is held. The engine queue echoes leases for main only while
    /// main showed it was alive within `mainAliveWindowUS` (2 s); past that the echoes stop, and the Host's held-input
    /// watchdog lets go of the button once the echoes have been missing for its held-input limit: after the 2 s grace
    /// plus that limit, not before, and exactly once.
    @Test func w10c_aHeldButtonIsLetGoOfOnceAfterMainGoesStale() async throws {
        let rig = Rig("stale-held")
        try await rig.startAndOpen()
        #expect(rig.send(DarkoInputKind.buttonDown, x: 40, y: 40, a: 1))
        try #require(await rig.until { rig.host.inputLeaseStatus?.heldButtons == [0] })
        let limitMS = UInt64(try #require(rig.host.inputLeaseStatus?.heldInputMaxAgeMs))
        let graceMS = DarkoViewerSession.mainAliveWindowUS / 1000
        let heartbeatMS = UInt64(HostInputLeaseGate.defaultHeartbeatMs)
        let acks = rig.toHost(DarkoInputLeaseAck.sub)

        // From here main runs nothing: no housekeeping, no hop. The leases go on, a heartbeat apart.
        var releasedAtMS: UInt64?
        var elapsedMS: UInt64 = 0
        while elapsedMS < graceMS + limitMS + 2_000 {
            rig.clock.advance(ms: heartbeatMS)
            elapsedMS += heartbeatMS
            rig.heartbeat()
            rig.runQueueOnly(ms: 3)
            if releasedAtMS == nil, !rig.synthetic.isEmpty { releasedAtMS = elapsedMS }
        }
        let releasedAt = try #require(releasedAtMS, "the Host let go of the button")
        #expect(releasedAt > graceMS + limitMS, "not before the grace and the limit (\(releasedAt) ms)")
        #expect(releasedAt <= graceMS + limitMS + heartbeatMS, "at the first heartbeat past them (\(releasedAt) ms)")
        #expect(rig.toHost(DarkoInputLeaseAck.sub) == acks + Int(graceMS / heartbeatMS),
                "echoed off main for the 2 s grace only")
        #expect(rig.synthetic == [TestInput(kind: 3, x: 40, y: 40, a: 1, b: 0)], "once")
        #expect(rig.host.inputLeaseStatus?.heldButtons.isEmpty == true)
        // Main is back: it takes the backlog in and echoes it late; nothing more is let go of.
        await rig.idle(0.3)
        #expect(rig.synthetic.count == 1)
        #expect(rig.hostLog.lines(with: "held input, Viewer silent past").count == 1)
        rig.end()
    }
}

private func w10Mode(_ pixelWidth: Int, _ pixelHeight: Int, points width: Int, _ height: Int)
    -> DarkoHostSession.DisplayMode {
    DarkoHostSession.DisplayMode(pixelWidth: pixelWidth, pixelHeight: pixelHeight, width: width, height: height)
}
