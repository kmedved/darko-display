// darko-display (MIT). When a session moves up to the USB cable (M3 blueprint §2.6), and when the Viewer browses
// peer-to-peer (§3.4).
@testable import DarkoDirect
import GlassActTransport
import Testing

struct LinkUpgradePolicyTests {
    let t0 = ContinuousClock.now

    @Test func cableSettlesForTwoSeconds() {
        let policy = LinkUpgradePolicy()
        #expect(policy.decide(current: .udp, cableListedSince: t0, refused: false, now: t0) == .wait(until: t0 + .seconds(2)))
        #expect(policy.decide(current: .udp, cableListedSince: t0, refused: false, now: t0 + .milliseconds(1999))
                == .wait(until: t0 + .seconds(2)))
        #expect(policy.decide(current: .udp, cableListedSince: t0, refused: false, now: t0 + .seconds(2)) == .moveUp)
        #expect(policy.decide(current: .ice, cableListedSince: t0, refused: false, now: t0 + .seconds(3)) == .moveUp)
        #expect(policy.decide(current: .peerToPeer, cableListedSince: t0, refused: false, now: t0 + .seconds(3)) == .moveUp)
        #expect(policy.decide(current: .udp, cableListedSince: nil, refused: false, now: t0 + .seconds(3)) == .stay, "no cable")
        #expect(policy.decide(current: nil, cableListedSince: t0, refused: false, now: t0 + .seconds(3)) == .stay,
                "not connected: the selector already puts USB first")
    }

    @Test func movesUpAtMostEveryFiveSeconds() {
        var policy = LinkUpgradePolicy()
        policy.didMoveUp(at: t0 + .seconds(10))
        // A fresh listing (the cable re-plugged) still settles, and the hysteresis holds after it.
        let listed = t0 + .seconds(11)
        #expect(policy.decide(current: .udp, cableListedSince: listed, refused: false, now: t0 + .seconds(13))
                == .wait(until: t0 + .seconds(15)))
        #expect(policy.decide(current: .udp, cableListedSince: listed, refused: false, now: t0 + .seconds(15)) == .moveUp)
        // Settle governs when it's later than the hysteresis.
        #expect(policy.decide(current: .udp, cableListedSince: t0 + .seconds(14), refused: false, now: t0 + .seconds(15))
                == .wait(until: t0 + .seconds(16)))
    }

    @Test func failedMovesBackOff5To60Seconds() {
        #expect((0..<7).map(LinkUpgradePolicy.upWait) == [5, 10, 20, 40, 60, 60, 60].map(Duration.seconds))
        var policy = LinkUpgradePolicy()
        var waits: [Duration] = []
        var now = t0 + .seconds(100)
        for _ in 0..<6 {
            policy.didMoveUp(at: now)
            policy.moveFailed(at: now)
            guard case .wait(let until) = policy.decide(current: .udp, cableListedSince: t0, refused: false, now: now)
            else { Issue.record("expected a wait"); return }
            waits.append(until - now)
            #expect(policy.decide(current: .udp, cableListedSince: t0, refused: false, now: until) == .moveUp)
            now = until
        }
        #expect(waits == [5, 10, 20, 40, 60, 60].map(Duration.seconds))
        policy.moveSucceeded()
        #expect(policy.failures == 0)
        #expect(policy.decide(current: .udp, cableListedSince: t0, refused: false, now: now + .seconds(5)) == .moveUp,
                "only the hysteresis remains")
    }

    @Test func refusedListingIsNeverTried() {
        let policy = LinkUpgradePolicy()
        #expect(policy.decide(current: .udp, cableListedSince: t0, refused: true, now: t0 + .seconds(3600)) == .stay)
    }

    @Test func alreadyOnUSBNeverMoves() {
        var policy = LinkUpgradePolicy()
        #expect(policy.decide(current: .usb, cableListedSince: t0, refused: false, now: t0 + .seconds(3600)) == .stay)
        policy.moveFailed(at: t0)
        #expect(policy.decide(current: .usb, cableListedSince: t0, refused: false, now: t0 + .seconds(3600)) == .stay)
    }

    // MARK: NearbyPolicy

    @Test func nearbyBrowsesOnlyWhileNotConnected() {
        let at3 = t0 + .seconds(3)
        #expect(NearbyPolicy.decide(connected: true, askedNearby: true, remembered: true, listed: 0, now: at3,
                                    searchingSince: t0) == .init(browseP2P: false, showSearchButton: false))
        #expect(NearbyPolicy.decide(connected: false, askedNearby: false, remembered: false, listed: 0, now: at3,
                                    searchingSince: t0) == .init(browseP2P: false, showSearchButton: true))
        #expect(NearbyPolicy.decide(connected: false, askedNearby: true, remembered: false, listed: 0, now: at3,
                                    searchingSince: t0) == .init(browseP2P: true, showSearchButton: false))
        #expect(NearbyPolicy.decide(connected: false, askedNearby: false, remembered: true, listed: 2, now: at3,
                                    searchingSince: t0) == .init(browseP2P: true, showSearchButton: false))
    }

    @Test func searchButtonAfterThreeSecondsOfNothing() {
        let decide = { (listed: Int, now: ContinuousClock.Instant) in
            NearbyPolicy.decide(connected: false, askedNearby: false, remembered: false, listed: listed, now: now,
                                searchingSince: t0).showSearchButton
        }
        #expect(!decide(0, t0 + .milliseconds(2999)))
        #expect(decide(0, t0 + .seconds(3)))
        #expect(!decide(1, t0 + .seconds(10)), "something is listed")
        #expect(!NearbyPolicy.decide(connected: false, askedNearby: false, remembered: false, listed: 0,
                                     now: t0 + .seconds(10), searchingSince: nil).showSearchButton, "not searching")
        #expect(NearbyPolicy.nextChange(connected: false, askedNearby: false, listed: 0, now: t0 + .seconds(1),
                                        searchingSince: t0) == t0 + .seconds(3))
        #expect(NearbyPolicy.nextChange(connected: false, askedNearby: false, listed: 0, now: t0 + .seconds(3),
                                        searchingSince: t0) == nil)
    }
}
