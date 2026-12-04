import DarkoCore
import Foundation
import Testing

@Suite("Picture in Picture policy")
struct PiPPolicyTests {
    typealias P = PiPPolicy
    static let on = P.State(active: true, paused: false)
    static let paused = P.State(active: true, paused: true)

    @Test func constants() {
        #expect(P.defaultOn == false)
        #expect(P.pausedLimit == 600 && P.startSettle == 1.0 && P.endSettle == 0.5 && P.leaseMargin == 1)
        #expect(P.State.off == P.State(active: false, paused: false))
    }

    // MARK: Offered

    /// All 128 inputs: it qualifies only with everything on and nothing covering, and is offered only when chosen.
    @Test func qualifiesAndOfferedTable() {
        for bits in 0 ..< 128 {
            func bit(_ i: Int) -> Bool { bits & (1 << i) != 0 }
            let s = P.Session(switchOn: bit(0), supported: bit(1), connected: bit(2), streaming: bit(3),
                              pictureCame: bit(4), covered: bit(5), appLockOK: bit(6))
            let expected = bits == 0b101_1111
            #expect(s.qualifies == expected, "bits \(bits)")
            #expect(s.offered(chosen: true) == expected)
            #expect(s.offered(chosen: false) == false)
        }
    }

    // MARK: App Lock

    @Test func appLockGate() {
        // App Lock off: any relock setting allows it.
        for relock: TimeInterval in [0, 1, 60, 300, 900] {
            #expect(P.allowedByAppLock(required: false, relockSeconds: relock))
        }
        // "Immediately" never offers it; a relock leaves time for the lease.
        #expect(!P.allowedByAppLock(required: true, relockSeconds: 0))
        #expect(!P.allowedByAppLock(required: true, relockSeconds: 1)) // a lease of nothing
        #expect(P.allowedByAppLock(required: true, relockSeconds: 60))
        #expect(P.allowedByAppLock(required: true, relockSeconds: 900))
        // Not offered under "Immediately".
        let s = P.Session(switchOn: true, supported: true, connected: true, streaming: true, pictureCame: true,
                          covered: false,
                          appLockOK: P.allowedByAppLock(required: true, relockSeconds: 0))
        #expect(!s.offered(chosen: true))
    }

    @Test func leaseDeadline() {
        #expect(P.leaseDeadline(backgroundedAt: 100, required: true, relockSeconds: 60) == 159)
        #expect(P.leaseDeadline(backgroundedAt: 100, required: true, relockSeconds: 900) == 999)
        #expect(P.leaseDeadline(backgroundedAt: 100, required: false, relockSeconds: 60) == nil)
        // "Immediately": already past, so it stops at once.
        #expect(P.leaseDeadline(backgroundedAt: 100, required: true, relockSeconds: 0) == 99)
        let at = Date(timeIntervalSinceReferenceDate: 800_000_000)
        #expect(P.leaseDeadline(backgroundedAt: at, required: true, relockSeconds: 300) == at + 299)
        #expect(P.leaseDeadline(backgroundedAt: at, required: false, relockSeconds: 300) == nil)
        // Always before App Lock's relock (`now − backgroundedAt ≥ relock`) comes due.
        for relock: TimeInterval in [60, 300, 900] {
            let lease = P.leaseDeadline(backgroundedAt: 1_000, required: true, relockSeconds: relock)!
            #expect(lease - 1_000 < relock)
        }
    }

    // MARK: While it shows

    /// All 32 inputs of `endsSession`: only a stop (active → inactive) with the app in the background.
    @Test func endsSessionOnlyInTheBackground() {
        for bits in 0 ..< 32 {
            func bit(_ i: Int) -> Bool { bits & (1 << i) != 0 }
            let old = P.State(active: bit(0), paused: bit(1))
            let new = P.State(active: bit(2), paused: bit(3))
            let fg = bit(4)
            #expect(P.endsSession(from: old, to: new, appForeground: fg) == (old.active && !new.active && !fg))
        }
        #expect(P.endsSession(from: Self.on, to: .off, appForeground: false)) // stopped in the background
        #expect(P.endsSession(from: Self.paused, to: .off, appForeground: false))
        #expect(!P.endsSession(from: Self.on, to: .off, appForeground: true)) // back in front
        #expect(!P.endsSession(from: Self.on, to: Self.paused, appForeground: false)) // a pause keeps it
        #expect(!P.endsSession(from: .off, to: .off, appForeground: false)) // never had it
    }

    @Test func onlyInPiPAndSound() {
        for pip in [P.State.off, Self.on, Self.paused] {
            for scene in [false, true] {
                #expect(P.onlyInPiP(sceneForegroundActive: scene, pip: pip) == (pip.active && !scene))
                for app in [false, true] {
                    #expect(P.soundHeard(appForeground: app, sceneForeground: scene, pip: pip)
                            == ((app && scene) || (pip.active && !pip.paused)))
                }
            }
        }
        #expect(P.soundHeard(appForeground: false, sceneForeground: false, pip: Self.on))
        #expect(!P.soundHeard(appForeground: false, sceneForeground: false, pip: Self.paused))
        #expect(!P.soundHeard(appForeground: true, sceneForeground: false, pip: .off)) // another window in front
        #expect(P.frozen(Self.paused) && !P.frozen(Self.on) && !P.frozen(P.State(active: false, paused: true)))
    }

    @Test func whatEachEndingStops() {
        for ending in P.Ending.allCases {
            #expect(!P.stops(ending, pip: .off))
            #expect(P.stops(ending, pip: Self.paused))
            #expect(P.stops(ending, pip: Self.on) == (ending != .pausedTooLong))
        }
        #expect(P.Ending.allCases.count == 6)
    }

    // MARK: Lifecycle

    @Test func lifecyclePauseLandsExactlyOnItsDeadline() throws {
        // A pause time whose `(p + 600) − p` rounds below 600: the look is against the due time, so it still stops.
        var p = 0.001
        while (p + 600) - p >= 600 { p = p * 1.37 + 0.011 }
        #expect((p + P.pausedLimit) - p < P.pausedLimit)

        var l = P.Lifecycle()
        #expect(l.willStart() == P.Lifecycle.Effects(invalidate: true))
        #expect(l.willStart() == .none) // already active
        let pause = l.setPlaying(false, now: p)
        #expect(pause == P.Lifecycle.Effects(invalidate: true, lookAt: p + 600))
        #expect(l.state == Self.paused && l.pausedAt == p)
        // A second pause keeps the first's time.
        #expect(l.setPlaying(false, now: p + 5).lookAt == p + 600)
        #expect(l.pausedAt == p)
        let due = try #require(pause.lookAt)
        #expect(l.tick(now: due.nextDown) == P.Lifecycle.Effects(lookAt: due))
        #expect(l.tick(now: due) == P.Lifecycle.Effects(stop: .pausedTooLong))
        #expect(l.tick(now: due + 100).stop == .pausedTooLong) // until AVKit says it stopped
        #expect(l.ended() == .none)
        #expect(l.state == .off && l.pausedAt == nil)
        #expect(l.tick(now: due + 200) == .none)
    }

    @Test func lifecyclePlayPauseAndEndings() {
        var l = P.Lifecycle()
        // Nothing while off.
        #expect(l.setPlaying(false, now: 1) == .none && l.state == .off)
        #expect(l.ending(.sessionEnded) == .none && l.ending(.appLockLocked) == .none)
        _ = l.willStart()
        _ = l.setPlaying(false, now: 10)
        #expect(l.setPlaying(true, now: 20) == P.Lifecycle.Effects(invalidate: true))
        #expect(l.state == Self.on && l.pausedAt == nil)
        #expect(l.tick(now: 10_000) == .none) // playing: nothing due
        #expect(l.ending(.pausedTooLong) == .none) // only a pause ends that way
        for ending in P.Ending.allCases where ending != .pausedTooLong {
            #expect(l.ending(ending) == P.Lifecycle.Effects(stop: ending))
        }
        _ = l.ended()
        // Starting again begins fresh.
        #expect(l.willStart() == P.Lifecycle.Effects(invalidate: true))
        #expect(l.state == Self.on)
    }

    @Test func lifecycleAppLockLease() {
        var l = P.Lifecycle()
        // Backgrounded at 100 with a 60 s relock: the lease is set before AVKit starts it.
        let lease = P.leaseDeadline(backgroundedAt: 100, required: true, relockSeconds: 60)
        #expect(l.setLease(until: lease, now: 100) == .none) // not active yet
        #expect(l.willStart() == P.Lifecycle.Effects(invalidate: true, lookAt: 159))
        #expect(l.tick(now: 158.5) == P.Lifecycle.Effects(lookAt: 159))
        // A pause due later than the lease: the lease is looked at first.
        #expect(l.setPlaying(false, now: 120).lookAt == 159)
        #expect(l.tick(now: 159) == P.Lifecycle.Effects(stop: .appLockLease))
        _ = l.ended()
        #expect(l.leaseEndsAt == nil) // the lease ends with it

        // A pause due before the lease is looked at first.
        var m = P.Lifecycle()
        _ = m.setLease(until: 10_000, now: 0)
        _ = m.willStart()
        #expect(m.setPlaying(false, now: 50).lookAt == 650)
        #expect(m.tick(now: 650).stop == .pausedTooLong)

        // A deadline already past stops it at once; a cleared lease (back in front) stops nothing.
        var n = P.Lifecycle()
        _ = n.willStart()
        #expect(n.setLease(until: 99, now: 100) == P.Lifecycle.Effects(stop: .appLockLease))
        #expect(n.setLease(until: nil, now: 100) == .none)
        #expect(n.tick(now: 1_000_000) == .none)
    }

    // MARK: Frame rate

    @Test func cadenceTiers() {
        func c(_ w: Int, _ h: Int, offered: Bool = false, low: Bool = false, hot: Bool = false) -> P.Cadence {
            P.cadence(offeredOnly: offered, frameBytes: P.frameBytes(width: w, height: h), lowPower: low,
                      thermalSerious: hot)
        }
        #expect(P.frameBytes(width: 2560, height: 1600) == 16_384_000)
        #expect(P.frameBytes(width: -1, height: 10) == 0)
        // Active.
        #expect(c(1920, 1080) == P.Cadence(fps: 30))
        #expect(c(2560, 1600) == P.Cadence(fps: 30))
        #expect(P.cadence(offeredOnly: false, frameBytes: 16 << 20, lowPower: false, thermalSerious: false).fps == 30)
        #expect(P.cadence(offeredOnly: false, frameBytes: (16 << 20) + 1, lowPower: false, thermalSerious: false)
                == P.Cadence(fps: 20))
        #expect(c(3840, 2160) == P.Cadence(fps: 20))
        #expect(P.cadence(offeredOnly: false, frameBytes: 36 << 20, lowPower: false, thermalSerious: false)
                == P.Cadence(fps: 20))
        #expect(P.cadence(offeredOnly: false, frameBytes: (36 << 20) + 1, lowPower: false, thermalSerious: false)
                == P.Cadence(fps: 15, downscaleByTwo: true))
        #expect(c(5120, 2880) == P.Cadence(fps: 15, downscaleByTwo: true))
        // Low Power Mode or heat halves it, never below 10.
        #expect(c(2560, 1600, low: true) == P.Cadence(fps: 15))
        #expect(c(2560, 1600, hot: true) == P.Cadence(fps: 15))
        #expect(c(3840, 2160, low: true, hot: true) == P.Cadence(fps: 10))
        #expect(c(5120, 2880, hot: true) == P.Cadence(fps: 10, downscaleByTwo: true))
        // Only offered: at most 4 Hz, whatever else; a large canvas is halved already.
        #expect(c(2560, 1600, offered: true) == P.Cadence(fps: 4))
        #expect(c(2560, 1600, offered: true, low: true, hot: true) == P.Cadence(fps: 4))
        #expect(c(5120, 2880, offered: true) == P.Cadence(fps: 4, downscaleByTwo: true))
        // Every active rate is within 10…30.
        for bytes in stride(from: 0, through: 80 << 20, by: 1 << 20) {
            for low in [false, true] {
                let fps = P.cadence(offeredOnly: false, frameBytes: bytes, lowPower: low, thermalSerious: false).fps
                #expect((P.minimumActiveFPS ... 30).contains(fps))
            }
        }
    }

    // MARK: Which window

    @Test func chooseWindowCases() {
        typealias W = P.Window<Int>
        // The most recently used of the foreground windows that qualify.
        let ws = [W(id: 1, foregroundActive: true, qualifies: true, lastUsedAt: 10),
                  W(id: 2, foregroundActive: true, qualifies: true, lastUsedAt: 30),
                  W(id: 3, foregroundActive: true, qualifies: false, lastUsedAt: 50), // doesn't qualify
                  W(id: 4, foregroundActive: false, qualifies: true, lastUsedAt: 90)] // not in front
        #expect(P.chooseWindow(ws, previous: nil) == 2)
        #expect(P.chooseWindow(ws, previous: 4) == 2) // a window in front decides
        // Never used counts as earliest; on a tie, the first listed.
        #expect(P.chooseWindow([W(id: 1, foregroundActive: true, qualifies: true),
                                W(id: 2, foregroundActive: true, qualifies: true, lastUsedAt: 0)], previous: nil) == 2)
        #expect(P.chooseWindow([W(id: 1, foregroundActive: true, qualifies: true),
                                W(id: 2, foregroundActive: true, qualifies: true)], previous: nil) == 1)
        #expect(P.chooseWindow([W(id: 5, foregroundActive: true, qualifies: true, lastUsedAt: 7),
                                W(id: 6, foregroundActive: true, qualifies: true, lastUsedAt: 7)], previous: 6) == 5)
        // In front but none qualifies: none, whatever came before.
        #expect(P.chooseWindow([W(id: 1, foregroundActive: true, qualifies: false)], previous: 1) == nil)
        // None in front (Darko on its way out): the last choice stands while it is listed.
        let away = [W(id: 1, foregroundActive: false, qualifies: true, lastUsedAt: 99),
                    W(id: 2, foregroundActive: false, qualifies: false)]
        #expect(P.chooseWindow(away, previous: 2) == 2)
        #expect(P.chooseWindow(away, previous: 3) == nil) // closed
        #expect(P.chooseWindow(away, previous: nil) == nil)
        #expect(P.chooseWindow([W](), previous: 1) == nil)
        // Any identifier type.
        let named = [P.Window(id: "a", foregroundActive: true, qualifies: true, lastUsedAt: 1),
                     P.Window(id: "b", foregroundActive: true, qualifies: true, lastUsedAt: 2)]
        #expect(P.chooseWindow(named, previous: nil) == "b")
    }

    /// 20,000 random sets of windows against a plainly written reference.
    @Test func chooseWindowRandom() {
        var rng = SplitMix64(seed: 0x919_2026)
        for _ in 0 ..< 20_000 {
            let count = Int(rng.next() % 5)
            let ws = (0 ..< count).map { i in
                P.Window(id: i, foregroundActive: rng.next() % 2 == 0, qualifies: rng.next() % 3 != 0,
                         lastUsedAt: rng.next() % 4 == 0 ? nil : Double(rng.next() % 4))
            }
            let previous: Int? = rng.next() % 3 == 0 ? nil : Int(rng.next() % 6)
            let expected: Int?
            if ws.contains(where: \.foregroundActive) {
                let candidates = ws.filter { $0.foregroundActive && $0.qualifies }
                let latest = candidates.map { $0.lastUsedAt ?? -.infinity }.max()
                expected = candidates.first { ($0.lastUsedAt ?? -.infinity) == latest }?.id
            } else {
                expected = ws.contains { $0.id == previous } ? previous : nil
            }
            #expect(P.chooseWindow(ws, previous: previous) == expected)
        }
    }
}
