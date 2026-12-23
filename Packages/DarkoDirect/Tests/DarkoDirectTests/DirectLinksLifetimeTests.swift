// darko-display (MIT). A `DirectLinks` released without `stop()` cancels what it started: both `NWBrowser`s (which
// otherwise browse, and hold their sockets, for the life of the process) and the Nearby policy's timer.
@testable import DarkoDirect
import DarkoTestSupport
import Foundation
import Network
import Testing

@Suite(.serialized) @MainActor struct DirectLinksLifetimeTests {
    static func defaults() -> UserDefaults {
        UserDefaults(suiteName: "DirectLinksLifetimeTests.\(UUID().uuidString)") ?? .standard
    }

    /// Records `browser` reaching `.cancelled` (DirectLinks sets no state handler of its own).
    static func watchCancel(_ browser: NWBrowser) -> Locked<Bool> {
        let cancelled = Locked(false)
        browser.stateUpdateHandler = { state in
            if case .cancelled = state { cancelled.set(true) }
        }
        return cancelled
    }

    static func isCancelled(_ browser: NWBrowser, _ seen: Locked<Bool>) -> Bool {
        if seen.get() { return true }
        if case .cancelled = browser.state { return true }
        return false
    }

    @Test func releasingStartedLinksCancelsTheNetworkBrowseAndThePolicyTimer() async throws {
        var links: DirectLinks? = DirectLinks(defaults: Self.defaults())
        weak let released = links
        links?.start()
        let browser = try #require(links?.networkBrowser)
        // Searching with nothing listed: the policy wakes at the "Search Nearby" deadline.
        let wake = try #require(links?.policyWake)
        let cancelled = Self.watchCancel(browser)
        #expect(!wake.isCancelled)

        links = nil
        #expect(released == nil, "nothing else holds it: its browse handler and timer hold it weakly")
        #expect(wake.isCancelled)
        #expect(await eventually(5) { Self.isCancelled(browser, cancelled) })
    }

    @Test func releasingLinksMidSearchCancelsThePeerToPeerBrowseToo() async throws {
        var links: DirectLinks? = DirectLinks(defaults: Self.defaults())
        weak let released = links
        links?.start()
        links?.searchNearby()
        #expect(links?.isBrowsingPeerToPeer == true)
        let network = try #require(links?.networkBrowser)
        let peerToPeer = try #require(links?.peerToPeerBrowser)
        let networkCancelled = Self.watchCancel(network), peerToPeerCancelled = Self.watchCancel(peerToPeer)

        links = nil
        #expect(released == nil)
        #expect(await eventually(5) {
            Self.isCancelled(network, networkCancelled) && Self.isCancelled(peerToPeer, peerToPeerCancelled)
        })
    }

    @Test func stopThenReleaseIsQuiet() async throws {
        var links: DirectLinks? = DirectLinks(defaults: Self.defaults())
        weak let released = links
        links?.start()
        let browser = try #require(links?.networkBrowser)
        let cancelled = Self.watchCancel(browser)
        links?.stop()
        #expect(links?.networkBrowser == nil && links?.peerToPeerBrowser == nil)
        links = nil // deinit finds nothing left to cancel
        #expect(released == nil)
        #expect(await eventually(5) { Self.isCancelled(browser, cancelled) })
    }
}
