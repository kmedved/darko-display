// darko-display (MIT). Allowlist acks: `RelayHost` tracks the `v` it published and the `v` the Worker acked, and
// `waitForAllowAck` tells a revocation that took effect at the relay ("acked") from one still pending (offline,
// unposted, or unacked within the timeout).
import DarkoRelay
import Foundation
import Testing

@Suite(.serialized) @MainActor struct RelayAllowAckTests {
    static let base = URL(string: "wss://relay.test")!

    static func host(in room: FakeRelayRoom, reconnect: SignalingReconnectPolicy = .never) -> RelayHost {
        RelayHost(configuration: .init(baseURL: base, deviceName: "Test Mac", reconnect: reconnect,
                                       connector: room.connector),
                  signer: EphemeralRelaySigner()) { $0.cancel() }
    }

    @Test func publishedAndAckedVersionsTrackTheWorker() async throws {
        let room = FakeRelayRoom()
        let viewers = [EphemeralRelaySigner(), EphemeralRelaySigner()].map(\.fingerprint)
        let relayHost = Self.host(in: room)
        #expect(relayHost.publishedAllowVersion == 0 && relayHost.ackedAllowVersion == 0)
        #expect(await relayHost.waitForAllowAck(minVersion: 1, timeout: .seconds(5)) == false, "offline: at once")

        relayHost.start(allowedViewers: viewers)
        #expect(await eventually { relayHost.ackedAllowVersion > 0 })
        let first = relayHost.publishedAllowVersion
        #expect(relayHost.ackedAllowVersion == first)
        #expect(await room.allowVersion == first)
        #expect(await relayHost.waitForAllowAck(minVersion: first, timeout: .seconds(1)))

        // A removal the Worker is still tearing down: published, stored, not yet acked.
        await room.holdAllowAcks()
        relayHost.setAllowedViewers([viewers[0]])
        let second = relayHost.publishedAllowVersion
        #expect(second > first)
        #expect(await eventually { await room.allowVersion == second })
        #expect(relayHost.ackedAllowVersion == first)
        #expect(await relayHost.waitForAllowAck(minVersion: second, timeout: .milliseconds(100)) == false,
                "times out while the Worker holds the ack")

        // The ack lands while a waiter is parked.
        async let acked = relayHost.waitForAllowAck(minVersion: second, timeout: .seconds(10))
        try await Task.sleep(for: .milliseconds(50))
        await room.releaseAllowAcks()
        #expect(await acked)
        #expect(relayHost.ackedAllowVersion == second)

        // Unchanged list: nothing new to publish, the last ack still stands.
        relayHost.setAllowedViewers([viewers[0]])
        #expect(relayHost.publishedAllowVersion == second)
        #expect(await relayHost.waitForAllowAck(minVersion: relayHost.publishedAllowVersion, timeout: .seconds(1)))

        relayHost.stop()
    }

    @Test func aDropOrStopEndsTheWaitAsPending() async throws {
        let room = FakeRelayRoom()
        let viewer = EphemeralRelaySigner().fingerprint
        let relayHost = Self.host(in: room)
        relayHost.start(allowedViewers: [viewer])
        #expect(await eventually { relayHost.ackedAllowVersion > 0 })

        await room.holdAllowAcks()
        relayHost.setAllowedViewers([])
        let pending = relayHost.publishedAllowVersion
        async let dropped = relayHost.waitForAllowAck(minVersion: pending, timeout: .seconds(30))
        try await Task.sleep(for: .milliseconds(50))
        await room.dropAll()
        #expect(await dropped == false, "the socket dropped before the ack")
        #expect(await eventually { !relayHost.isOnline })
        #expect(relayHost.ackedAllowVersion < pending)

        // Changed while offline: unposted, so nothing to wait for until the next `ready` publishes it.
        relayHost.setAllowedViewers([viewer])
        #expect(await relayHost.waitForAllowAck(minVersion: 0, timeout: .seconds(1)) == false)
        relayHost.stop()
    }

    @Test func stopResolvesAParkedWaiter() async throws {
        let room = FakeRelayRoom()
        let relayHost = Self.host(in: room)
        relayHost.start(allowedViewers: [EphemeralRelaySigner().fingerprint])
        #expect(await eventually { relayHost.ackedAllowVersion > 0 })
        await room.holdAllowAcks()
        relayHost.setAllowedViewers([])
        async let stopped = relayHost.waitForAllowAck(minVersion: relayHost.publishedAllowVersion,
                                                      timeout: .seconds(30))
        try await Task.sleep(for: .milliseconds(50))
        relayHost.stop()
        #expect(await stopped == false)
    }
}
