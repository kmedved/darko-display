// darko-display (MIT). When the Viewer runs the peer-to-peer browse.
//
// AWDL costs every session on the radio jitter (p90 around 50–65 ms against about 4 ms), and the kernel turns it on
// for a peer-to-peer Bonjour browse. So the Viewer browses `_darko-p2p._udp` only while not connected, and only when
// the user asked ("Search Nearby") or a path race looks for a Host it once reached that way.
public enum NearbyPolicy {
    /// "Search Nearby" appears when nothing is listed this long after the search began.
    public static let searchButtonAfter: Duration = .seconds(3)

    public struct Decision: Sendable, Equatable {
        /// Run the peer-to-peer browse.
        public var browseP2P: Bool
        /// Offer "Search Nearby".
        public var showSearchButton: Bool
    }

    /// - Parameters:
    ///   - connected: a session is up (nothing browses peer-to-peer then).
    ///   - askedNearby: the user tapped "Search Nearby".
    ///   - remembered: a path race is looking for a Host remembered as reached over AWDL.
    ///   - listed: how many Hosts the screen lists now (network and Direct rows).
    ///   - searchingSince: when the screen began searching (nil: not searching).
    public static func decide(connected: Bool, askedNearby: Bool, remembered: Bool, listed: Int,
                              now: ContinuousClock.Instant, searchingSince: ContinuousClock.Instant?) -> Decision {
        guard !connected else { return Decision(browseP2P: false, showSearchButton: false) }
        let browse = askedNearby || remembered
        let waited = searchingSince.map { now - $0 >= searchButtonAfter } ?? false
        return Decision(browseP2P: browse, showSearchButton: !askedNearby && listed == 0 && waited)
    }

    /// When `decide` can next change its answer on its own (the search button's deadline), if it can.
    public static func nextChange(connected: Bool, askedNearby: Bool, listed: Int, now: ContinuousClock.Instant,
                                  searchingSince: ContinuousClock.Instant?) -> ContinuousClock.Instant? {
        guard !connected, !askedNearby, listed == 0, let searchingSince else { return nil }
        let at = searchingSince + searchButtonAfter
        return at > now ? at : nil
    }
}
