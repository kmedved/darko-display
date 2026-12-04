// darko-display (MIT). A nearby link's warm fallback (USB/AWDL blueprint §4.3): a dial over USB or Direct Wireless
// keeps its candidate (to refuse it, `DirectLinks.refuse`, if its session fails before it is ready, so the redial
// doesn't loop on it) and the relay session that was already connected beside it (`Selection.standbyRelay`), warm
// until the link's session is ready. Ready: the relay goes (`bye`). Failed first: the candidate is refused and the
// session fails over to the warm relay at once, before any full redial. Cancelled or superseded: the relay goes.
// Pure, so the rules are tested without a network.
struct LinkStandby<Candidate, Standby> {
    /// The link this dial runs over, until its session is ready.
    private(set) var candidate: Candidate?
    /// The warm relay beside it.
    private(set) var standby: Standby?

    /// A link dial is waiting for its session.
    var isPending: Bool { candidate != nil }

    /// A link dial started, with its warm relay if the selector had one connected. Returns a standby left from an
    /// earlier dial, to discard.
    @discardableResult
    mutating func adopt(_ candidate: Candidate, standby: Standby?) -> Standby? {
        let left = self.standby
        self.candidate = candidate
        self.standby = standby
        return left
    }

    /// The link's session is ready (its pinned handshake passed): the warm relay to discard, if any.
    mutating func ready() -> Standby? {
        defer { clear() }
        return standby
    }

    /// The link failed before it was ready: the candidate to refuse and the warm relay to fail over to (nil: redial).
    /// Nil when no link dial was waiting.
    mutating func failed() -> (candidate: Candidate, standby: Standby?)? {
        defer { clear() }
        guard let candidate else { return nil }
        return (candidate, standby)
    }

    /// The dial was cancelled or superseded: the warm relay to discard, if any.
    mutating func cancelled() -> Standby? {
        defer { clear() }
        return standby
    }

    private mutating func clear() {
        candidate = nil
        standby = nil
    }
}
