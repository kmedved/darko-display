import DarkoCore
import Testing

/// Fable review §2 (input lease): slow links, bounded held sets, View Only before tracking, and a rebuild's pointer.
/// `slowLinkEverOpens` and `heldMapsAreBounded` are ported from the review's `ReviewLeaseTests.swift`.
@MainActor
@Suite("Input lease hardening")
struct LeaseHardeningTests {
    // MARK: Slow links

    /// A healthy but slow link: the round trip alone is past the old 800 ms ceiling. 30 s of simulated time, a picture
    /// every 100 ms and a tap every 500 ms: the gate opens, and once open nearly every tap reaches the Mac.
    @Test(arguments: [100_000, 400_000, 600_000, 700_000, 800_000, 900_000, 1_200_000] as [UInt64])
    func slowLinkEverOpens(rttUS: UInt64) {
        let sim = LeaseSim(startMs: 0, rttUS: rttUS)
        sim.start()
        var taps = 0
        var t: Int64 = 0
        while t < 30_000 {
            t += 100
            sim.paint()
            if t % 500 == 0 {
                sim.tap(10, 10)
                taps += 1
            }
            sim.run(toMs: t)
        }
        let downs = sim.macInputs.filter { $0.kind == DarkoInputKind.buttonDown }.count
        #expect(sim.resumes > 0, "rtt \(rttUS / 1000) ms: the Viewer's gate never opened in 30 s")
        #expect(downs > 0, "rtt \(rttUS / 1000) ms: none of \(taps) taps reached the Mac in 30 s")
        // Usable, not just open once: it stays open (one opening), every tap after it lands, nothing expires.
        #expect(sim.resumes == 1 && sim.pauses.isEmpty, "rtt \(rttUS / 1000) ms: \(sim.pauses)")
        #expect(downs >= taps - 4, "rtt \(rttUS / 1000) ms: \(downs) of \(taps) taps reached the Mac")
        #expect(sim.hostDrops.allSatisfy { $0.reason != .expired }, "\(sim.hostDrops.map(\.reason))")
        #expect(!sim.host.linkTooSlowForLease)
        #expect(sim.host.maxAgeMs >= HostInputLeaseGate.maxAgeBoundsMs.lowerBound
                && sim.host.maxAgeMs <= HostInputLeaseGate.highLatencyMaxAgeCeilingMs)
    }

    /// The raised ceiling is no excuse to hold a drag through a blackout: on a 600 ms link a press held into a 6 s
    /// blackout pauses the Viewer and is let go of by the watchdog once the Viewer has been silent past the limit,
    /// and the gate opens again after the blackout.
    @Test func slowLinkBlackoutStillPausesAndReleases() throws {
        let sim = LeaseSim(startMs: 0, rttUS: 600_000)
        sim.start()
        #expect(sim.viewer.isOpen)
        let limit = Int64(sim.host.maxAgeMs)
        #expect(limit > 800 && limit <= 2000)
        let start = Int64((sim.nowUS - ms(0)) / 1000)
        sim.paint()
        sim.send(.down(40, 50))
        sim.run(toMs: start + 400)                      // the down reaches the Mac (one-way 300 ms)
        #expect(sim.macInputs == [.down(40, 50)] && sim.host.heldButtons == [0])
        sim.blackoutToViewer = ms(start + 400) ..< ms(start + 6400)
        sim.blackoutToHost = ms(start + 400) ..< ms(start + 6400)
        sim.run(toMs: start + 6000)
        #expect(sim.viewer.isPaused && sim.pauses.contains(.leaseExpired))
        let firing = try #require(sim.watchdogFirings.first)
        #expect(firing.releases == [.up(40, 50)])
        // Let go of within a few heartbeats of the limit, not at the end of the blackout.
        #expect(firing.at <= ms(start + 400 + limit + 500))
        #expect(sim.host.heldButtons.isEmpty)
        // The link comes back: the Viewer resyncs on the new generation and opens.
        var t = start + 6000
        while t < start + 12_000 {
            t += 100
            sim.paint()
            sim.run(toMs: t)
        }
        #expect(sim.viewer.isOpen && sim.resumes >= 2)
    }

    /// Past the wire's maximum nothing can keep the lease open: the gate says so (the Host logs it, the Viewer says
    /// the network is too slow).
    @Test func tooSlowLinkIsFlagged() {
        var gate = HostInputLeaseGate()
        gate.updateLinkEstimate(rttUS: 2_500_000, jitterUS: 0)
        #expect(gate.linkTooSlowForLease && gate.maxAgeMs == HostInputLeaseGate.highLatencyMaxAgeCeilingMs)
        let lease = gate.issueLease(nowUS: ms(0))
        #expect(lease.maxAgeMs == DarkoInputLease.maxAgeRange.upperBound)
        gate.updateLinkEstimate(rttUS: 30_000, jitterUS: 5_000)
        #expect(!gate.linkTooSlowForLease && gate.maxAgeMs == 365)   // 250 + 60 + 5 + 50
    }

    // MARK: The Host's lease clock

    /// The Host's lease clock never goes back, and counts what the uptime clock (Glass Act's `MonotonicClock`,
    /// `mach_absolute_time`) skips while the Mac sleeps: it is never behind it. An engine's arrival stamp (on the
    /// uptime clock) is carried over by its age.
    @Test func continuousClockIsMonotonicAndCountsSleep() {
        var last = ContinuousMonotonicClock.nowUS
        for _ in 0 ..< 10_000 {
            let now = ContinuousMonotonicClock.nowUS
            #expect(now >= last)
            last = now
        }
        let uptime = ContinuousMonotonicClock.uptimeUS
        let continuous = ContinuousMonotonicClock.nowUS
        #expect(continuous >= uptime)   // the difference is the time this Mac has slept since boot
        // A stamp 1 ms old by the uptime clock, after a 5 s sleep before it: 1 ms old on the continuous clock too.
        #expect(ContinuousMonotonicClock.continuous(fromUptimeUS: 9_000, uptimeNowUS: 10_000,
                                                    continuousNowUS: 5_010_000) == 5_009_000)
        // Out of order (a stamp ahead of the reading): now. Never below 0.
        #expect(ContinuousMonotonicClock.continuous(fromUptimeUS: 11_000, uptimeNowUS: 10_000,
                                                    continuousNowUS: 50_000) == 50_000)
        #expect(ContinuousMonotonicClock.continuous(fromUptimeUS: 0, uptimeNowUS: 10_000, continuousNowUS: 5) == 0)
        let carried = ContinuousMonotonicClock.continuous(fromUptimeUS: ContinuousMonotonicClock.uptimeUS)
        #expect(carried <= ContinuousMonotonicClock.nowUS)
    }

    /// Ages measured across a sleep: a token issued before the Mac slept 10 s is 10 s old when it wakes, past any
    /// limit (on the uptime clock it would have looked a few ms old).
    @Test func tokensAgeAcrossSleep() {
        var gate = HostInputLeaseGate()
        let first = gate.issueLease(nowUS: ms(0))
        _ = gate.acceptResync(DarkoInputResync(generation: 1, token: first.token, surfacePresentedSeq: 1), nowUS: ms(1))
        let lease = gate.issueLease(nowUS: ms(2))
        gate.stageStamp(DarkoInputStamp(generation: 1, token: lease.token))
        #expect(gate.evaluateInput(kind: DarkoInputKind.buttonDown, x: 1, y: 1, a: 1, b: 0, nowUS: ms(3)).isAllowed)
        // The Mac sleeps 10 s; the continuous clock moved 10 s on, so the held press is overdue at once.
        #expect(gate.isHeldInputOverdue(nowUS: ms(10_003)))
        gate.stageStamp(DarkoInputStamp(generation: 1, token: lease.token))
        #expect(gate.evaluateInput(kind: DarkoInputKind.move, x: 2, y: 2, a: 0, b: 0, nowUS: ms(10_004)).dropReason
                == .expired)
    }

    // MARK: Held sets

    /// The gate tracks a held button under whatever number the INPUT carries (`b` is an i32 on the wire) and a held
    /// key under any i32 key code: bounded, and the presses past the bound are refused, never injected.
    @Test func heldMapsAreBounded() {
        var gate = HostInputLeaseGate()
        let first = gate.issueLease(nowUS: ms(0))
        #expect(gate.acceptResync(DarkoInputResync(generation: first.generation, token: first.token,
                                                   surfacePresentedSeq: 1), nowUS: ms(1)).isAccepted)
        let lease = gate.issueLease(nowUS: ms(2))
        let n = 20_000
        var refusedButtons = 0, refusedKeys = 0
        for i in 0 ..< n {
            gate.stageStamp(DarkoInputStamp(generation: lease.generation, token: lease.token))
            let down = gate.evaluateInput(kind: DarkoInputKind.buttonDown, x: 1, y: 1, a: 1, b: 1000 + i, nowUS: ms(3))
            gate.stageStamp(DarkoInputStamp(generation: lease.generation, token: lease.token))
            let key = gate.evaluateInput(kind: DarkoInputKind.keyDown, x: 100_000 + i, y: 0, a: 0, b: 0, nowUS: ms(3))
            if i == 0 { #expect(down.isAllowed && key.isAllowed) }
            if down.dropReason == .tooManyHeld { refusedButtons += 1 }
            if key.dropReason == .tooManyHeld { refusedKeys += 1 }
        }
        #expect(gate.heldButtons.count == HostInputLeaseGate.maxHeldButtons)
        #expect(gate.heldKeys.count == HostInputLeaseGate.maxHeldKeys)
        #expect(refusedButtons == n - HostInputLeaseGate.maxHeldButtons)
        #expect(refusedKeys == n - HostInputLeaseGate.maxHeldKeys)
        // A refused press is never tracked, so its up is an orphan; a held one's up still goes through, and a repeat
        // of a key already down is no new key.
        gate.stageStamp(DarkoInputStamp(generation: lease.generation, token: lease.token, isRelease: true))
        #expect(gate.evaluateInput(kind: DarkoInputKind.buttonUp, x: 1, y: 1, a: 1, b: 1000 + n - 1,
                                   nowUS: ms(3)).dropReason == .orphanRelease)
        gate.stageStamp(DarkoInputStamp(generation: lease.generation, token: lease.token))
        #expect(gate.evaluateInput(kind: DarkoInputKind.keyDown, x: 100_000, y: 0, a: 0, b: 0, nowUS: ms(3)).isAllowed)
        gate.stageStamp(DarkoInputStamp(generation: lease.generation, token: lease.token, isRelease: true))
        #expect(gate.evaluateInput(kind: DarkoInputKind.buttonUp, x: 1, y: 1, a: 1, b: 1000, nowUS: ms(3)).isAllowed)
        #expect(gate.heldButtons.count == HostInputLeaseGate.maxHeldButtons - 1)
        // Room again: a new button is tracked.
        gate.stageStamp(DarkoInputStamp(generation: lease.generation, token: lease.token))
        #expect(gate.evaluateInput(kind: DarkoInputKind.buttonDown, x: 1, y: 1, a: 1, b: 0, nowUS: ms(3)).isAllowed)
        #expect(gate.releaseAll().count == HostInputLeaseGate.maxHeldButtons + HostInputLeaseGate.maxHeldKeys)
    }

    // MARK: View Only

    /// A View Only peer's input is refused before the gate tracks it: no held button or key, no pointer, its stamp
    /// used up. What the session held from before the peer became View Only is let go of, once.
    @Test func viewOnlyIsRefusedBeforeTracking() {
        var gate = HostInputLeaseGate()
        let first = gate.issueLease(nowUS: ms(0))
        _ = gate.acceptResync(DarkoInputResync(generation: 1, token: first.token, surfacePresentedSeq: 1), nowUS: ms(1))
        let lease = gate.issueLease(nowUS: ms(2))
        gate.stageStamp(DarkoInputStamp(generation: lease.generation, token: lease.token))
        #expect(gate.evaluateInput(kind: DarkoInputKind.buttonDown, x: 7, y: 8, a: 1, b: 0, nowUS: ms(3)).isAllowed)
        // The key turns View Only mid-press: the next input lets go of the held button, at the last pointer.
        gate.stageStamp(DarkoInputStamp(generation: lease.generation, token: lease.token))
        #expect(gate.refuseViewOnly() == .drop(.viewOnly, syntheticReleases: [.buttonUp(button: 0, x: 7, y: 8,
                                                                                         clicks: 1)]))
        for _ in 0 ..< 1000 {
            gate.stageStamp(DarkoInputStamp(generation: lease.generation, token: lease.token))
            #expect(gate.refuseViewOnly() == .drop(.viewOnly, syntheticReleases: []))
        }
        #expect(gate.heldButtons.isEmpty && gate.heldKeys.isEmpty)
        // The stamp was used up: an unstamped INPUT behind it is refused as such.
        #expect(gate.evaluateInput(kind: DarkoInputKind.move, x: 1, y: 1, a: 0, b: 0, nowUS: ms(4)).dropReason
                == .missingStamp)
    }

    // MARK: In-session rebuild

    /// A drag held across an in-session rebuild at another size is let go of where it was, carried into the new
    /// picture's pixels, never at the old picture's coordinates read in the new one.
    @Test func rebuildRemapsTheReleasePoint() {
        var gate = HostInputLeaseGate()
        let first = gate.issueLease(nowUS: ms(0))
        _ = gate.acceptResync(DarkoInputResync(generation: 1, token: first.token, surfacePresentedSeq: 1), nowUS: ms(1))
        let lease = gate.issueLease(nowUS: ms(2))
        gate.stageStamp(DarkoInputStamp(generation: lease.generation, token: lease.token))
        #expect(gate.evaluateInput(kind: DarkoInputKind.buttonDown, x: 250, y: 100, a: 1, b: 0, nowUS: ms(3)).isAllowed)
        gate.stageStamp(DarkoInputStamp(generation: lease.generation, token: lease.token))
        #expect(gate.evaluateInput(kind: DarkoInputKind.move, x: 255, y: 100, a: 0, b: 0, nowUS: ms(4)).isAllowed)
        // 1000×500 → 2000×1000 (a scale back to native): (255, 100) is (510, 200) now.
        gate.remapPointer(fromWidth: 1000, fromHeight: 500, toWidth: 2000, toHeight: 1000)
        #expect(gate.invalidateGeneration(reason: .reconnect) == [.buttonUp(button: 0, x: 510, y: 200, clicks: 1)])

        // The same size changes nothing; a point past the new edge is kept inside it; size 0 forgets it.
        var same = HostInputLeaseGate()
        let l = same.issueLease(nowUS: ms(0))
        _ = same.acceptResync(DarkoInputResync(generation: 1, token: l.token, surfacePresentedSeq: 1), nowUS: ms(1))
        let l2 = same.issueLease(nowUS: ms(2))
        same.stageStamp(DarkoInputStamp(generation: 1, token: l2.token))
        _ = same.evaluateInput(kind: DarkoInputKind.move, x: 999, y: 499, a: 0, b: 0, nowUS: ms(3))
        same.remapPointer(fromWidth: 1000, fromHeight: 500, toWidth: 1000, toHeight: 500)
        #expect(same.lastPointer?.x == 999 && same.lastPointer?.y == 499)
        same.remapPointer(fromWidth: 1000, fromHeight: 500, toWidth: 500, toHeight: 250)
        #expect(same.lastPointer?.x == 499 && same.lastPointer?.y == 249)   // 499.5 → 500 → kept at 499
        same.remapPointer(fromWidth: 0, fromHeight: 0, toWidth: 500, toHeight: 250)
        #expect(same.lastPointer == nil)
    }
}
