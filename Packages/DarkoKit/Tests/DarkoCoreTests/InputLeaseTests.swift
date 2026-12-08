import DarkoCore
import Testing

/// One INPUT as it reached the Mac (an accepted one, or a synthetic release).
struct MacInput: Equatable, CustomStringConvertible {
    var kind: UInt8, x: Int, y: Int, a: Int, b: Int
    init(_ kind: UInt8, _ x: Int, _ y: Int, _ a: Int, _ b: Int) {
        self.kind = kind
        self.x = x
        self.y = y
        self.a = a
        self.b = b
    }
    init(_ r: SyntheticRelease) { self.init(r.kind, r.x, r.y, r.a, r.b) }
    var description: String { "k\(kind)(\(x),\(y),\(a),\(b))" }

    static func down(_ x: Int, _ y: Int, button: Int = 0, clicks: Int = 1) -> MacInput {
        MacInput(DarkoInputKind.buttonDown, x, y, clicks, button)
    }
    static func up(_ x: Int, _ y: Int, button: Int = 0, clicks: Int = 1) -> MacInput {
        MacInput(DarkoInputKind.buttonUp, x, y, clicks, button)
    }
    static func move(_ x: Int, _ y: Int) -> MacInput { MacInput(DarkoInputKind.move, x, y, 0, 0) }
    static func keyDown(_ code: Int, flags: Int = 0) -> MacInput { MacInput(DarkoInputKind.keyDown, code, 0, flags, 0) }
    static func keyUp(_ code: Int, flags: Int = 0) -> MacInput { MacInput(DarkoInputKind.keyUp, code, 0, flags, 0) }
}

/// Time zero (`ms(0)`), far from 0 so a scenario can start before it.
let leaseOriginUS: UInt64 = 100_000_000

func ms(_ v: Int64) -> UInt64 { UInt64(Int64(leaseOriginUS) + v * 1000) }

func lease(_ generation: UInt16, _ token: UInt32) -> DarkoInputLease {
    DarkoInputLease(generation: generation, token: token, maxAgeMs: 350, heartbeatMs: 125)
}

/// A deterministic Host ↔ Viewer link at 1 ms resolution: Host heartbeat leases (each preceded by the held-input
/// watchdog), the Viewer's gate and its lease echoes, resyncs and their acks, ordered reliable control streams both
/// ways (QUIC: a message sent into a blackout, or arriving during one, is delivered after it ends, in order: nothing is
/// lost, everything is late), and surfaces presented a few ms after their checkpoint arrives.
@MainActor
final class LeaseSim {
    enum ToViewer { case lease(DarkoInputLease), surface(UInt32), resyncAck(DarkoInputResyncAck) }
    enum ToHost { case input(DarkoInputStamp?, MacInput), resync(DarkoInputResync), leaseAck(DarkoInputLeaseAck) }

    var host: HostInputLeaseGate
    let viewer = ViewerInputLeaseState()
    private(set) var nowUS: UInt64
    let oneWayUS: UInt64
    let presentDelayUS: UInt64 = 8_000
    var blackoutToViewer: Range<UInt64>?
    var blackoutToHost: Range<UInt64>?
    /// Heartbeats stop while false (the Host isn't interactive).
    var heartbeating = true
    /// The Viewer echoes every lease it receives (`INPUT_LEASE_ACK`).
    var echoLeases = true
    /// The session's static-desktop checkpoint: closed, the second lease since the pause with nothing waiting to be
    /// presented counts as a presented surface (`DarkoViewerSession.leaseArrived`).
    var checkpointOnSecondLease = false
    /// Extra one-way delay for what is sent while set (a jitter spike); FIFO still holds.
    var extraToViewerUS: UInt64 = 0
    var extraToHostUS: UInt64 = 0
    /// What the Viewer received in one tick is one delivery.
    private(set) var deliveries: [(at: UInt64, leases: Int)] = []
    private var leasesSinceClose = 0
    private var resyncDue = false

    private var toViewer: [(at: UInt64, msg: ToViewer)] = []
    private var toHost: [(at: UInt64, msg: ToHost)] = []
    private var presents: [(at: UInt64, seq: UInt32)] = []
    private var nextHeartbeatUS: UInt64
    private var surfaceSeq: UInt32 = 0

    /// What reached the Mac, and when.
    private(set) var injected: [(at: UInt64, input: MacInput)] = []
    /// INPUTs the Host refused, with why.
    private(set) var hostDrops: [(reason: HostInputDropReason, input: MacInput)] = []
    /// Inputs the Viewer's gate dropped.
    private(set) var viewerDrops: [MacInput] = []
    /// Every stamp the Viewer sent, with its input.
    private(set) var stamped: [(stamp: DarkoInputStamp, input: MacInput)] = []
    private(set) var issued: [(at: UInt64, lease: DarkoInputLease)] = []
    private(set) var pauses: [ViewerInputPauseReason] = []
    /// When the Viewer's gate reopened (`onResumed`).
    private(set) var resumedAt: [UInt64] = []
    private(set) var resyncsSent: [DarkoInputResync] = []
    private(set) var resyncOutcomes: [HostInputResyncOutcome] = []
    private(set) var resyncAcksSent: [DarkoInputResyncAck] = []
    /// Lease echoes the Host counted.
    private(set) var leaseAcksValid = 0
    /// Each time the Host's held-input watchdog let go of what the session held, and what it injected.
    private(set) var watchdogFirings: [(at: UInt64, releases: [MacInput])] = []

    var macInputs: [MacInput] { injected.map(\.input) }
    var resumes: Int { resumedAt.count }

    /// `deferResync`: the session's way, the resync goes out once the tick's delivery has all been applied
    /// (`onResyncReady`, `sendReadyResync`); otherwise the moment it is due.
    init(startMs: Int64 = -1000, rttUS: UInt64 = 20_000, jitterUS: UInt64 = 0, deferResync: Bool = false) {
        nowUS = ms(startMs)
        oneWayUS = rttUS / 2
        nextHeartbeatUS = ms(startMs)
        host = HostInputLeaseGate()
        host.updateLinkEstimate(rttUS: rttUS, jitterUS: jitterUS)
        viewer.onPaused = { [unowned self] in
            self.pauses.append($0)
            self.leasesSinceClose = 0
        }
        if deferResync { viewer.onResyncReady = { [unowned self] in self.resyncDue = true } }
        viewer.onResumed = { [unowned self] in self.resumedAt.append(self.nowUS) }
        viewer.onNeedsResync = { [unowned self] in
            self.resyncsSent.append($0)
            self.sendToHost(.resync($0))
        }
    }

    /// The Host's first lease and picture, then run until the Viewer has resynced and the Host acknowledged it.
    func start() {
        heartbeat()
        paint()
        let deadline = nowUS + 1_000_000
        while !viewer.isOpen, nowUS < deadline { run(toUS: nowUS + 1000) }
    }

    // MARK: Host actions

    /// The Host sends a picture checkpoint (a painted frame, or the ordered checkpoint of an unchanged desktop).
    func paint() {
        surfaceSeq += 1
        sendToViewer(.surface(surfaceSeq))
    }

    /// The Host invalidates its tokens now; its releases reach the Mac, and the new generation's lease goes out.
    func invalidate(_ reason: HostInputLeaseGate.InvalidationReason) -> [MacInput] {
        let releases = host.invalidateGeneration(reason: reason).map(MacInput.init)
        for r in releases { injected.append((nowUS, r)) }
        heartbeat()
        return releases
    }

    // MARK: Viewer actions

    /// One input recognised on the Viewer now: stamped (or dropped) synchronously, then sent.
    func send(_ input: MacInput) {
        switch viewer.prepareInput(kind: input.kind, nowUS: nowUS) {
        case let .stamp(stamp):
            stamped.append((stamp, input))
            sendToHost(.input(stamp, input))
        case .drop:
            viewerDrops.append(input)
        }
    }

    func tap(_ x: Int, _ y: Int) {
        send(.down(x, y))
        send(.up(x, y))
    }

    /// An INPUT with no stamp ahead of it (a broken Viewer).
    func sendUnstamped(_ input: MacInput) { sendToHost(.input(nil, input)) }

    // MARK: Clock

    func run(toMs t: Int64) { run(toUS: ms(t)) }

    func run(toUS target: UInt64) {
        while nowUS < target {
            nowUS += 1000
            if heartbeating, nowUS >= nextHeartbeatUS { heartbeat() }
            var leasesDelivered = 0
            while let first = toViewer.first, first.at <= nowUS {
                toViewer.removeFirst()
                switch first.msg {
                case let .lease(lease):
                    leasesDelivered += 1
                    if echoLeases { sendToHost(.leaseAck(DarkoInputLeaseAck(echoing: lease))) }
                    viewer.receiveLease(lease, nowUS: nowUS)
                    if checkpointOnSecondLease, !viewer.isOpen, viewer.awaitingHostConfirmation == nil {
                        leasesSinceClose += 1
                        if leasesSinceClose >= 2, presents.isEmpty {
                            viewer.noteSurfacePresented(seq: max(viewer.lastPresentedSeq, 1), nowUS: nowUS)
                        }
                    }
                case let .surface(seq): presents.append((nowUS + presentDelayUS, seq))
                case let .resyncAck(ack): viewer.receiveResyncAck(ack, nowUS: nowUS)
                }
            }
            while let first = toHost.first, first.at <= nowUS {
                toHost.removeFirst()
                switch first.msg {
                case let .input(stamp, input): deliverInput(stamp, input)
                case let .resync(resync):
                    let outcome = host.acceptResync(resync, nowUS: nowUS)
                    resyncOutcomes.append(outcome)
                    for r in outcome.syntheticReleases { injected.append((nowUS, MacInput(r))) }
                    if let lease = outcome.lease { sendLease(lease) }
                    if let ack = outcome.ack {
                        resyncAcksSent.append(ack)
                        sendToViewer(.resyncAck(ack))
                    }
                case let .leaseAck(ack):
                    if host.noteLeaseAck(ack, nowUS: nowUS) { leaseAcksValid += 1 }
                }
            }
            if leasesDelivered > 0 { deliveries.append((nowUS, leasesDelivered)) }
            while let first = presents.first, first.at <= nowUS {
                presents.removeFirst()
                viewer.noteSurfacePresented(seq: first.seq, nowUS: nowUS)
            }
            // The end of this tick's delivery (the session's engine-queue → main barrier).
            if resyncDue {
                resyncDue = false
                viewer.sendReadyResync(nowUS: nowUS)
            }
            viewer.pollExpiry(nowUS: nowUS)
        }
    }

    // MARK: Plumbing

    /// The Host's heartbeat: the held-input watchdog, then the lease (the new generation's, when the watchdog fired).
    private func heartbeat() {
        if let expiry = host.checkHeldInputDeadline(nowUS: nowUS) {
            let releases = expiry.syntheticReleases.map(MacInput.init)
            for r in releases { injected.append((nowUS, r)) }
            watchdogFirings.append((nowUS, releases))
            sendLease(expiry.lease)
        } else {
            sendLease(host.issueLease(nowUS: nowUS))
        }
        nextHeartbeatUS = nowUS + UInt64(host.heartbeatMs) * 1000
    }

    private func sendLease(_ lease: DarkoInputLease) {
        issued.append((nowUS, lease))
        sendToViewer(.lease(lease))
    }

    private func deliverInput(_ stamp: DarkoInputStamp?, _ input: MacInput) {
        if let stamp { host.stageStamp(stamp) }
        let decision = host.evaluateInput(kind: input.kind, x: input.x, y: input.y, a: input.a, b: input.b,
                                          nowUS: nowUS)
        switch decision {
        case .allow:
            injected.append((nowUS, input))
        case let .drop(reason, releases):
            hostDrops.append((reason, input))
            for r in releases { injected.append((nowUS, MacInput(r))) }
        }
    }

    private func arrival(sentAt: UInt64, blackout: Range<UInt64>?, after last: UInt64?) -> UInt64 {
        var at = sentAt + oneWayUS
        if let b = blackout, b.contains(sentAt) || b.contains(at) { at = b.upperBound + oneWayUS }
        return max(at, last ?? 0)
    }

    private func sendToViewer(_ msg: ToViewer) {
        let at = arrival(sentAt: nowUS, blackout: blackoutToViewer, after: toViewer.last?.at)
        toViewer.append((max(at, nowUS + oneWayUS + extraToViewerUS), msg))
    }

    private func sendToHost(_ msg: ToHost) {
        let at = arrival(sentAt: nowUS, blackout: blackoutToHost, after: toHost.last?.at)
        toHost.append((max(at, nowUS + oneWayUS + extraToHostUS), msg))
    }
}

@Suite("Input freshness lease (0x50–0x54)")
struct InputLeaseTests {
    // MARK: Wire

    @Test func numbersAndFeature() {
        #expect(DarkoWire.Sub.inputLease == 0x50 && DarkoWire.Sub.inputStamp == 0x51
                && DarkoWire.Sub.inputResync == 0x52 && DarkoWire.Sub.inputResyncAck == 0x53
                && DarkoWire.Sub.inputLeaseAck == 0x54)
        #expect(DarkoFeatures.inputLease.rawValue == 1 << 5)
        #expect(DarkoFeatures.all.rawValue == 0x1FF && DarkoFeatures.all.contains(.inputLease))
        #expect(DarkoFeatures.leaseAcrossRescale.rawValue == 1 << 8 && DarkoFeatures.all.contains(.leaseAcrossRescale))
        // An M3 peer (0xFF) keeps the lease across a rescale off.
        #expect(!DarkoFeatures.all.intersection(DarkoFeatures(rawValue: 0xFF)).contains(.leaseAcrossRescale))
        // A peer without the bit keeps it off: the features in force are the intersection.
        #expect(!DarkoFeatures.all.intersection([.fidelity, .audio, .overview]).contains(.inputLease))
        #expect(DarkoInputLease.payloadLength == 10 && DarkoInputStamp.payloadLength == 7
                && DarkoInputResync.payloadLength == 10 && DarkoInputResyncAck.payloadLength == 10
                && DarkoInputLeaseAck.payloadLength == 6)
    }

    @Test func leaseBytes() {
        let m = DarkoExtMessage.inputLease(DarkoInputLease(generation: 0x0102, token: 0x0304_0506, maxAgeMs: 350,
                                                           heartbeatMs: 125))
        #expect(m.encodeBody() == [0x50, 0x02, 0x01, 0x06, 0x05, 0x04, 0x03, 0x5E, 0x01, 0x7D, 0x00])
        #expect(m.encodeTLV() == [0xDA, 0x0B, 0x50, 0x02, 0x01, 0x06, 0x05, 0x04, 0x03, 0x5E, 0x01, 0x7D, 0x00])
        #expect(DarkoWire.decodeControlTLV(m.encodeTLV()) == m)
        #expect(m.encodePayload().count == DarkoInputLease.payloadLength)
        let edges = DarkoExtMessage.inputLease(DarkoInputLease(generation: 0xFFFF, token: .max, maxAgeMs: 2000,
                                                               heartbeatMs: 50))
        #expect(edges.encodeBody() == [0x50, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xD0, 0x07, 0x32, 0x00])
        #expect(DarkoExtMessage.decode(body: edges.encodeBody()) == edges)
    }

    @Test func stampBytes() {
        let press = DarkoExtMessage.inputStamp(DarkoInputStamp(generation: 7, token: 0x0A0B_0C0D))
        #expect(press.encodeBody() == [0x51, 0x07, 0x00, 0x0D, 0x0C, 0x0B, 0x0A, 0x00])
        #expect(press.encodeTLV() == [0xDA, 0x08, 0x51, 0x07, 0x00, 0x0D, 0x0C, 0x0B, 0x0A, 0x00])
        #expect(DarkoWire.decodeControlTLV(press.encodeTLV()) == press)
        let release = DarkoExtMessage.inputStamp(DarkoInputStamp(generation: 7, token: 0x0A0B_0C0D, isRelease: true))
        #expect(release.encodeBody() == [0x51, 0x07, 0x00, 0x0D, 0x0C, 0x0B, 0x0A, 0x01])
        #expect(DarkoExtMessage.decode(body: release.encodeBody()) == release)
        // Unknown flag bits are ignored (a newer Viewer's).
        #expect(DarkoExtMessage.decode(body: [0x51, 0x07, 0x00, 0x0D, 0x0C, 0x0B, 0x0A, 0xFE]) == press)
        #expect(DarkoExtMessage.decode(body: [0x51, 0x07, 0x00, 0x0D, 0x0C, 0x0B, 0x0A, 0xFF]) == release)
    }

    @Test func resyncBytes() {
        let m = DarkoExtMessage.inputResync(DarkoInputResync(generation: 0x0203, token: 0x1122_3344,
                                                             surfacePresentedSeq: 0x5566_7788))
        #expect(m.encodeBody() == [0x52, 0x03, 0x02, 0x44, 0x33, 0x22, 0x11, 0x88, 0x77, 0x66, 0x55])
        #expect(m.encodeTLV() == [0xDA, 0x0B, 0x52, 0x03, 0x02, 0x44, 0x33, 0x22, 0x11, 0x88, 0x77, 0x66, 0x55])
        #expect(DarkoWire.decodeControlTLV(m.encodeTLV()) == m)
    }

    @Test func resyncAckBytes() {
        let resync = DarkoInputResync(generation: 0x0203, token: 0x1122_3344, surfacePresentedSeq: 0x5566_7788)
        let ack = DarkoInputResyncAck(acking: resync)
        #expect(ack == DarkoInputResyncAck(generation: 0x0203, echoedToken: 0x1122_3344,
                                           surfacePresentedSeq: 0x5566_7788))
        #expect(ack.acks(resync))
        #expect(!DarkoInputResyncAck(generation: 0x0203, echoedToken: 0x1122_3345, surfacePresentedSeq: 0x5566_7788)
            .acks(resync))
        #expect(!DarkoInputResyncAck(generation: 0x0203, echoedToken: 0x1122_3344, surfacePresentedSeq: 0x5566_7789)
            .acks(resync))
        #expect(!DarkoInputResyncAck(generation: 0x0204, echoedToken: 0x1122_3344, surfacePresentedSeq: 0x5566_7788)
            .acks(resync))
        let m = DarkoExtMessage.inputResyncAck(ack)
        #expect(m.encodeBody() == [0x53, 0x03, 0x02, 0x44, 0x33, 0x22, 0x11, 0x88, 0x77, 0x66, 0x55])
        #expect(m.encodeTLV() == [0xDA, 0x0B, 0x53, 0x03, 0x02, 0x44, 0x33, 0x22, 0x11, 0x88, 0x77, 0x66, 0x55])
        #expect(DarkoWire.decodeControlTLV(m.encodeTLV()) == m)
        #expect(m.encodePayload().count == DarkoInputResyncAck.payloadLength)
    }

    @Test func leaseAckBytes() {
        let lease = DarkoInputLease(generation: 0x0102, token: 0x0304_0506, maxAgeMs: 350, heartbeatMs: 125)
        let m = DarkoExtMessage.inputLeaseAck(DarkoInputLeaseAck(echoing: lease))
        #expect(m == .inputLeaseAck(DarkoInputLeaseAck(generation: 0x0102, token: 0x0304_0506)))
        #expect(m.encodeBody() == [0x54, 0x02, 0x01, 0x06, 0x05, 0x04, 0x03])
        // 9 bytes on the wire with the TLV header: 72 B/s at the 125 ms heartbeat.
        #expect(m.encodeTLV() == [0xDA, 0x07, 0x54, 0x02, 0x01, 0x06, 0x05, 0x04, 0x03] && m.encodeTLV().count == 9)
        #expect(DarkoWire.decodeControlTLV(m.encodeTLV()) == m)
        #expect(m.encodePayload().count == DarkoInputLeaseAck.payloadLength)
    }

    @Test func malformedAndBounds() {
        func lease(maxAge: UInt16, heartbeat: UInt16) -> [UInt8] {
            [0x50, 1, 0, 9, 0, 0, 0, UInt8(maxAge & 0xFF), UInt8(maxAge >> 8), UInt8(heartbeat & 0xFF),
             UInt8(heartbeat >> 8)]
        }
        #expect(DarkoExtMessage.decode(body: lease(maxAge: 200, heartbeat: 50)) != nil)
        #expect(DarkoExtMessage.decode(body: lease(maxAge: 2000, heartbeat: 1000)) != nil)
        #expect(DarkoExtMessage.decode(body: lease(maxAge: 199, heartbeat: 125)) == nil)
        #expect(DarkoExtMessage.decode(body: lease(maxAge: 2001, heartbeat: 125)) == nil)
        #expect(DarkoExtMessage.decode(body: lease(maxAge: 0, heartbeat: 125)) == nil)
        #expect(DarkoExtMessage.decode(body: lease(maxAge: 350, heartbeat: 49)) == nil)
        #expect(DarkoExtMessage.decode(body: lease(maxAge: 350, heartbeat: 1001)) == nil)
        // The initializer clamps instead.
        let clamped = DarkoInputLease(generation: 1, token: 1, maxAgeMs: 10, heartbeatMs: 5000)
        #expect(clamped.maxAgeMs == 200 && clamped.heartbeatMs == 1000 && clamped.maxAgeUS == 200_000)
        #expect(DarkoInputLease(generation: 1, token: 1, maxAgeMs: 9999, heartbeatMs: 1).maxAgeMs == 2000)

        // Every truncation of every sub-op is malformed; bytes after the known fields are ignored.
        let whole: [DarkoExtMessage] = [
            .inputLease(DarkoInputLease(generation: 3, token: 4, maxAgeMs: 400, heartbeatMs: 125)),
            .inputStamp(DarkoInputStamp(generation: 3, token: 4, isRelease: true)),
            .inputResync(DarkoInputResync(generation: 3, token: 4, surfacePresentedSeq: 5)),
            .inputResyncAck(DarkoInputResyncAck(generation: 3, echoedToken: 4, surfacePresentedSeq: 5)),
            .inputLeaseAck(DarkoInputLeaseAck(generation: 3, token: 4)),
        ]
        for m in whole {
            let body = m.encodeBody()
            for n in 1 ..< body.count {
                #expect(DarkoExtMessage.decode(body: Array(body.prefix(n))) == nil, "sub \(m.sub), \(n) bytes")
            }
            #expect(DarkoExtMessage.decode(body: body + [0xEE, 0xEE]) == m)
            #expect(DarkoWire.decodeControlTLV(m.encodeTLV()) == m)
        }
        #expect(DarkoWire.decodeControlTLV([0xDA, 0x05, 0x50, 0x01, 0x00, 0x02, 0x00]) == nil) // short lease
    }

    // MARK: Age limit

    @Test func adaptiveMaxAge() {
        #expect(HostInputLeaseGate.maxAgeMs(rttUS: 0, jitterUS: 0, heartbeatMs: 125) == 350)
        #expect(HostInputLeaseGate.maxAgeMs(rttUS: 20_000, jitterUS: 5_000, heartbeatMs: 125) == 350) // 345
        #expect(HostInputLeaseGate.maxAgeMs(rttUS: 100_000, jitterUS: 10_000, heartbeatMs: 125) == 510)
        #expect(HostInputLeaseGate.maxAgeMs(rttUS: 100_001, jitterUS: 0, heartbeatMs: 125) == 501) // rounded up
        // A link whose own (base) round trip needs more than 800 ms raises the ceiling, up to the wire's 2000 ms.
        #expect(HostInputLeaseGate.maxAgeMs(rttUS: 300_000, jitterUS: 0, heartbeatMs: 125) == 900)
        #expect(HostInputLeaseGate.maxAgeMs(rttUS: 900_000, jitterUS: 0, heartbeatMs: 125) == 2000) // 2100
        #expect(HostInputLeaseGate.maxAgeCeilingMs(rttUS: 300_000, jitterUS: 0, heartbeatMs: 125) == 900)
        #expect(HostInputLeaseGate.maxAgeCeilingMs(rttUS: 0, jitterUS: 0, heartbeatMs: 125) == 800)
        // Jitter (the smoothed RTT's excess over the minimum: a blackout's, a spike's) never raises the ceiling.
        #expect(HostInputLeaseGate.maxAgeMs(rttUS: 400_000, jitterUS: 380_000, heartbeatMs: 125) == 800)
        #expect(HostInputLeaseGate.maxAgeCeilingMs(rttUS: 400_000, jitterUS: 380_000, heartbeatMs: 125) == 800)
        #expect(!HostInputLeaseGate.linkExceedsMaxAgeCeiling(rttUS: 900_000, jitterUS: 0, heartbeatMs: 125))
        #expect(!HostInputLeaseGate.linkExceedsMaxAgeCeiling(rttUS: 1_800_000, jitterUS: 0, heartbeatMs: 125))
        #expect(HostInputLeaseGate.linkExceedsMaxAgeCeiling(rttUS: 1_900_000, jitterUS: 0, heartbeatMs: 125))
        #expect(!HostInputLeaseGate.linkExceedsMaxAgeCeiling(rttUS: 1_900_000, jitterUS: 1_890_000, heartbeatMs: 125))
        // A bad estimate: the base is unknown (jitter as large as the RTT), so only the heartbeat sets the ceiling.
        #expect(HostInputLeaseGate.maxAgeMs(rttUS: .max, jitterUS: .max, heartbeatMs: 125) == 800)
        #expect(HostInputLeaseGate.maxAgeMs(rttUS: .max, jitterUS: .max, heartbeatMs: 1000) == 2000)
        #expect(HostInputLeaseGate.highLatencyMaxAgeCeilingMs == DarkoInputLease.maxAgeRange.upperBound)
        #expect(HostInputLeaseGate(heartbeatMs: 10).heartbeatMs == 50)

        // Each token keeps the limit it was issued with; a stamp is admitted for that plus the transit headroom.
        #expect(HostInputLeaseGate.transitHeadroomMs == 250)
        var gate = HostInputLeaseGate()
        let t0 = ms(0)
        let short = gate.issueLease(nowUS: t0)
        #expect(short.maxAgeMs == 350 && short.heartbeatMs == 125 && gate.admissionLimitMs == 600)
        gate.updateLinkEstimate(rttUS: 400_000, jitterUS: 380_000)
        let long = gate.issueLease(nowUS: t0)
        #expect(long.maxAgeMs == 800 && gate.maxAgeMs == 800 && gate.admissionLimitMs == 1050)
        #expect(!gate.linkTooSlowForLease)
        #expect(gate.acceptResync(DarkoInputResync(generation: 1, token: long.token, surfacePresentedSeq: 1),
                                  nowUS: t0).isAccepted)
        gate.stageStamp(DarkoInputStamp(generation: 1, token: short.token))
        #expect(gate.evaluateInput(kind: 1, x: 0, y: 0, a: 0, b: 0, nowUS: t0 + 600_001).dropReason == .expired)
        gate.stageStamp(DarkoInputStamp(generation: 1, token: long.token))
        #expect(gate.evaluateInput(kind: 1, x: 0, y: 0, a: 0, b: 0, nowUS: t0 + 600_001) == .allow)
        // Exactly at the admission limit is still young; a microsecond past it is not.
        gate.stageStamp(DarkoInputStamp(generation: 1, token: long.token))
        #expect(gate.evaluateInput(kind: 1, x: 0, y: 0, a: 0, b: 0, nowUS: t0 + 1_050_000) == .allow)
        gate.stageStamp(DarkoInputStamp(generation: 1, token: long.token))
        #expect(gate.evaluateInput(kind: 1, x: 0, y: 0, a: 0, b: 0, nowUS: t0 + 1_050_001).dropReason == .expired)
    }

    // MARK: Astra's 3-second blackout

    @Test @MainActor func threeSecondBlackout() throws {
        let sim = LeaseSim()
        sim.start()
        #expect(sim.viewer.isOpen && sim.resyncsSent.count == 1 && sim.resyncOutcomes.first?.isAccepted == true)
        #expect(!sim.host.awaitingResync)

        // Both directions go dark for 3 s at t = 0. Nothing is lost (QUIC is reliable); everything is late.
        sim.blackoutToViewer = ms(0) ..< ms(3000)
        sim.blackoutToHost = ms(0) ..< ms(3000)
        sim.run(toMs: 0)
        sim.tap(10, 20) // right before the gate can know: stamped and queued
        let t1 = try #require(sim.stamped.first?.stamp)
        #expect(sim.stamped.count == 2 && sim.viewerDrops.isEmpty && !t1.isRelease)

        // The lease ages out on the Viewer: "Connection paused" shows by itself, before anyone touches anything.
        sim.run(toMs: 400)
        #expect(sim.viewer.isPaused && sim.pauses == [.leaseExpired])

        sim.run(toMs: 1000)
        sim.tap(30, 40) // dropped at once (its up is let through, stamped with the last lease, and refused below)
        sim.run(toMs: 2000)
        sim.tap(50, 60)
        #expect(sim.viewerDrops == [.down(30, 40), .down(50, 60)])
        // Every stamp sent so far carries T1: the press at t = 0, then the ups let through while paused.
        #expect(sim.stamped.count == 4 && sim.stamped.allSatisfy { $0.stamp.token == t1.token })

        // t = 3000: the link is back and the Host's heartbeat issues a fresh token BEFORE the queued taps drain.
        sim.run(toMs: 3000)
        let t99 = try #require(sim.issued.last)
        #expect(t99.at == ms(3000) && t99.lease.token != t1.token && t99.lease.generation == t1.generation)
        #expect(sim.hostDrops.isEmpty && sim.injected.isEmpty) // nothing has drained yet
        sim.paint() // the Host repairs the picture

        sim.run(toMs: 3010)
        // Every queued input is older than the age limit by the Host's clock: zero expired actions reach the Mac,
        // although a newer token exists by now.
        #expect(sim.injected.isEmpty)
        #expect(sim.hostDrops.count == 4 && sim.hostDrops.allSatisfy { $0.reason == .expired })
        // The Viewer holds T99 but hasn't presented the current surface since: still closed.
        #expect(sim.viewer.lease == t99.lease && !sim.viewer.isOpen && sim.resyncsSent.count == 1)

        sim.run(toMs: 3018) // presented → INPUT_RESYNC; the gate stays closed until the Host confirms it
        let resync = try #require(sim.resyncsSent.last)
        #expect(resync.token == t99.lease.token && resync.generation == t99.lease.generation
                && resync.surfacePresentedSeq == 2)
        #expect(!sim.viewer.isOpen && sim.viewer.isPaused && sim.viewer.awaitingHostConfirmation == resync)
        #expect(sim.resumes == 1 && sim.resyncsSent.count == 2)

        sim.run(toMs: 3038) // accepted at 3028: a fresh lease, then INPUT_RESYNC_ACK, both here at 3038
        #expect(sim.resyncOutcomes.last?.isAccepted == true && sim.resyncAcksSent.last?.acks(resync) == true)
        #expect(sim.viewer.isOpen && sim.resumes == 2 && sim.resumedAt.last == ms(3038))
        let t100 = try #require(sim.issued.last)
        #expect(t100.at == ms(3028) && sim.viewer.lease == t100.lease)

        sim.tap(300, 400) // the first deliberate tap after the resync, stamped with the lease that came with the ack
        #expect(sim.stamped.suffix(2).allSatisfy { $0.stamp.token == t100.lease.token })
        sim.run(toMs: 3100)
        #expect(sim.macInputs == [.down(300, 400), .up(300, 400)]) // applied exactly once
        #expect(sim.injected.first?.at == ms(3048)) // tap time + one way
        #expect(sim.hostDrops.count == 4)
    }

    // MARK: Held drag and modifier

    @Test @MainActor func heldDragAndModifierReleasedOnceAcrossBlackout() throws {
        let sim = LeaseSim()
        sim.start()
        sim.run(toMs: -500)
        sim.send(.keyDown(58, flags: 0x80000)) // ⌥ held for an option-drag
        sim.run(toMs: -400)
        sim.send(.down(50, 60))
        sim.run(toMs: -300)
        sim.send(.move(70, 80))
        sim.run(toMs: -200)
        sim.send(.move(90, 100))
        sim.run(toMs: -100)
        #expect(sim.macInputs == [.keyDown(58, flags: 0x80000), .down(50, 60), .move(70, 80), .move(90, 100)])
        #expect(sim.host.heldButtons == [0] && sim.host.heldKeys == [58])

        sim.blackoutToViewer = ms(0) ..< ms(3000)
        sim.blackoutToHost = ms(0) ..< ms(3000)
        sim.run(toMs: 100)
        sim.send(.move(500, 500)) // still stamped (the lease is young), queued in the blackout
        sim.run(toMs: 1250)
        // The Host's held-input watchdog expires the generation once the Viewer's last echo (the lease issued at
        // -125, echoed back at -105) is older than the age limit: at the 250 ms heartbeat, exactly one button up (at
        // the last ACCEPTED pointer, not where the finger was) and one key up, button first.
        #expect(sim.watchdogFirings.count == 1 && sim.watchdogFirings.first?.at == ms(250))
        #expect(sim.watchdogFirings.first?.releases == [.up(90, 100), .keyUp(58)])
        #expect(sim.host.heldButtons.isEmpty && sim.host.heldKeys.isEmpty && sim.host.generation == 2)
        #expect(sim.host.lastInvalidation == .blackoutExpired)
        #expect(sim.invalidate(.blackoutExpired).isEmpty) // never twice
        #expect(sim.host.generation == 3)

        sim.run(toMs: 1500)
        sim.send(.up(600, 600)) // the finger lifts during the blackout: an up goes out on the old stamp
        sim.send(.keyUp(58))
        sim.run(toMs: 3000)
        sim.paint()
        sim.run(toMs: 3012)
        // The queued old-generation move and ups are refused and release nothing more.
        #expect(sim.hostDrops.map(\.reason) == [.staleGeneration, .staleGeneration, .staleGeneration])
        #expect(sim.macInputs == [.keyDown(58, flags: 0x80000), .down(50, 60), .move(70, 80), .move(90, 100),
                                  .up(90, 100), .keyUp(58)])
        // The new generation's lease came after a pause: the Viewer resyncs once its surface is presented, and
        // reopens on the Host's ack.
        sim.run(toMs: 3040)
        #expect(sim.viewer.isOpen && sim.resyncOutcomes.last?.isAccepted == true)
        #expect(sim.resyncsSent.last?.generation == 3)

        // The user presses the same button again in the new generation…
        sim.send(.down(200, 210))
        sim.run(toMs: 3060)
        #expect(sim.host.heldButtons == [0])
        // …and only now does a delayed old-generation button up show up (as if from a stale queue): ignored, and
        // the new press stays down.
        sim.host.stageStamp(DarkoInputStamp(generation: 1, token: 2, isRelease: true))
        #expect(sim.host.evaluateInput(kind: 3, x: 600, y: 600, a: 1, b: 0, nowUS: ms(3060))
                == .drop(.staleGeneration, syntheticReleases: []))
        #expect(sim.host.heldButtons == [0])
        sim.send(.up(220, 230))
        sim.run(toMs: 3100)
        #expect(Array(sim.macInputs.suffix(2)) == [.down(200, 210), .up(220, 230)])
        let ups = sim.macInputs.filter { $0.kind == DarkoInputKind.buttonUp }
        #expect(ups == [.up(90, 100), .up(220, 230)])
        #expect(sim.macInputs.filter { $0.kind == DarkoInputKind.keyUp } == [.keyUp(58)])
        #expect(sim.watchdogFirings.count == 1)
    }

    /// Wave 11: every refusal and every closed gate has its own log name (the `in_drop_<name>` fields); the gate tells,
    /// read-only, the stamp staged for the next INPUT and a token's age from issue, for the Host's immediate drop line,
    /// and reading them changes nothing.
    @Test func dropReasonsAndTheirStampsForTheLogs() {
        let names = HostInputDropReason.allCases.map(\.logName)
        #expect(Set(names).count == HostInputDropReason.allCases.count && names.allSatisfy { !$0.isEmpty })
        #expect(HostInputDropReason.expired.logName == "expired" && HostInputDropReason.staleGeneration.logName == "stale_gen")
        let pauses: [ViewerInputPauseReason] = [.awaitingFirstLease, .leaseExpired, .generationChanged]
        #expect(pauses.map(\.dropLogName) == ["lease_first", "lease_expired", "lease_generation"])

        var gate = HostInputLeaseGate()
        let l1 = gate.issueLease(nowUS: ms(0))
        _ = gate.acceptResync(DarkoInputResync(generation: 1, token: l1.token, surfacePresentedSeq: 1), nowUS: ms(0))
        #expect(gate.stagedStamp == nil)
        let stamp = DarkoInputStamp(generation: 1, token: l1.token, isRelease: false)
        gate.stageStamp(stamp)
        #expect(gate.stagedStamp == stamp)
        #expect(gate.tokenAgeUS(generation: 1, token: l1.token, nowUS: ms(812)) == 812_000)
        #expect(gate.tokenAgeUS(generation: 2, token: l1.token, nowUS: ms(812)) == nil, "another generation's")
        #expect(gate.tokenAgeUS(generation: 1, token: 999, nowUS: ms(812)) == nil, "never issued")
        // Still staged: the INPUT behind it is judged as before (and expired at 812 ms, past 350 + 250).
        #expect(gate.evaluateInput(kind: DarkoInputKind.buttonDown, x: 1, y: 1, a: 1, b: 0, nowUS: ms(812))
                == .drop(.expired, syntheticReleases: []))
        #expect(gate.stagedStamp == nil, "used up by the INPUT")
    }

    @Test func expiredInputReleasesWhatItsLeaseHeldOnce() {
        var gate = HostInputLeaseGate()
        let t0 = ms(0)
        let l1 = gate.issueLease(nowUS: t0)
        #expect(gate.acceptResync(DarkoInputResync(generation: 1, token: l1.token, surfacePresentedSeq: 1),
                                  nowUS: t0) == .accepted(lease: DarkoInputLease(generation: 1, token: 2,
                                                                                 maxAgeMs: 350, heartbeatMs: 125),
                                                          syntheticReleases: [],
                                                          ack: DarkoInputResyncAck(generation: 1,
                                                                                   echoedToken: l1.token,
                                                                                   surfacePresentedSeq: 1)))
        func input(_ token: UInt32, _ kind: UInt8, _ x: Int, _ y: Int, _ a: Int, _ b: Int,
                   at: UInt64) -> HostInputDecision {
            gate.stageStamp(DarkoInputStamp(generation: 1, token: token, isRelease: DarkoInputKind.isRelease(kind)))
            return gate.evaluateInput(kind: kind, x: x, y: y, a: a, b: b, nowUS: at)
        }
        #expect(input(l1.token, 5, 8, 0, 0, 0, at: t0 + 1000) == .allow) // 'c'
        #expect(input(l1.token, 5, 55, 0, 0x100000, 0, at: t0 + 2000) == .allow) // ⌘
        #expect(input(l1.token, 5, 8, 0, 0x100000, 0, at: t0 + 3000) == .allow) // auto-repeat: still one 'c'
        #expect(input(l1.token, 2 | DarkoInputKind.agentFlag, 5, 6, 2, 1, at: t0 + 4000) == .allow) // right dbl
        #expect(gate.heldKeys == [8, 55] && gate.heldButtons == [1] && gate.lastPointer?.x == 5)

        // Two seconds later an input on that lease arrives: dropped, and everything it held is let go of once —
        // buttons first, ordinary keys before modifiers, the click count kept.
        #expect(input(l1.token, 1, 900, 900, 0, 0, at: t0 + 2_000_000)
                == .drop(.expired, syntheticReleases: [.buttonUp(button: 1, x: 5, y: 6, clicks: 2),
                                                       .keyUp(keyCode: 8), .keyUp(keyCode: 55)]))
        #expect(gate.heldKeys.isEmpty && gate.heldButtons.isEmpty)
        #expect(input(l1.token, 1, 900, 900, 0, 0, at: t0 + 2_000_100) == .drop(.expired, syntheticReleases: []))
        #expect(input(l1.token, 3, 900, 900, 2, 1, at: t0 + 2_000_200) == .drop(.expired, syntheticReleases: []))
        // The real ups arriving later on a fresh token are orphans now: never a second up.
        let l3 = gate.issueLease(nowUS: t0 + 2_000_000)
        #expect(input(l3.token, 6, 55, 0, 0, 0, at: t0 + 2_000_300) == .drop(.orphanRelease, syntheticReleases: []))
        #expect(input(l3.token, 3, 1, 1, 2, 1, at: t0 + 2_000_400) == .drop(.orphanRelease, syntheticReleases: []))

        // A press stamped after the refused input's token stays down.
        #expect(input(l3.token, 5, 56, 0, 0, 0, at: t0 + 2_000_500) == .allow) // ⇧ on the fresh token
        #expect(input(l1.token, 1, 0, 0, 0, 0, at: t0 + 2_000_600) == .drop(.expired, syntheticReleases: []))
        #expect(gate.heldKeys == [56])
        #expect(gate.releaseAll() == [.keyUp(keyCode: 56)] && gate.releaseAll().isEmpty)
    }

    /// A trackpad scroll gesture (kind 8, Glass Act Wave 8.1) a paused Viewer leaves open — its end dropped at the
    /// closed gate — is ended by the Host with everything else held: the fingers' gesture cancelled, or its momentum
    /// ended, once, at the last pointer. A gesture that ended on its own needs nothing.
    @Test func anOpenScrollGestureEndsWithTheRest() {
        func session() -> (HostInputLeaseGate, (UInt32, UInt8, Int, Int, Int, Int) -> HostInputDecision, UInt32) {
            var gate = HostInputLeaseGate()
            let l1 = gate.issueLease(nowUS: ms(0))
            _ = gate.acceptResync(DarkoInputResync(generation: 1, token: l1.token, surfacePresentedSeq: 1), nowUS: ms(0))
            return (gate, { _, _, _, _, _, _ in .allow }, l1.token)
        }
        func phased(_ gate: inout HostInputLeaseGate, _ token: UInt32, phase: Int, momentum: Int,
                    at: UInt64) -> HostInputDecision {
            gate.stageStamp(DarkoInputStamp(generation: 1, token: token,
                                            isRelease: DarkoInputKind.isRelease(DarkoInputKind.phasedScroll)))
            return gate.evaluateInput(kind: DarkoInputKind.phasedScroll, x: 0, y: 0, a: 0, b: phase | momentum << 8,
                                      nowUS: at)
        }
        var (gate, _, token) = session()
        gate.stageStamp(DarkoInputStamp(generation: 1, token: token, isRelease: false))
        #expect(gate.evaluateInput(kind: DarkoInputKind.move, x: 30, y: 40, a: 0, b: 0, nowUS: ms(1)) == .allow)
        #expect(phased(&gate, token, phase: 1, momentum: 0, at: ms(2)) == .allow) // began
        #expect(phased(&gate, token, phase: 2, momentum: 0, at: ms(3)) == .allow) // changed — then the end is lost
        #expect(gate.isHeldInputOverdue(nowUS: ms(5_000)), "an open gesture counts as held")
        #expect(gate.releaseAll() == [.scrollGestureEnd(momentum: false, x: 30, y: 40)])
        #expect(gate.releaseAll().isEmpty, "once")
        #expect(SyntheticRelease.scrollGestureEnd(momentum: false, x: 1, y: 2)
                    == SyntheticRelease(kind: 8, x: 1, y: 2, a: 0, b: 4), "the fingers' gesture: cancelled")

        // Fingers lifted, momentum coasting: it's the momentum that ends.
        (gate, _, token) = session()
        #expect(phased(&gate, token, phase: 1, momentum: 0, at: ms(2)) == .allow)
        #expect(phased(&gate, token, phase: 3, momentum: 0, at: ms(3)) == .allow) // ended
        #expect(phased(&gate, token, phase: 0, momentum: 1, at: ms(4)) == .allow) // momentum began
        #expect(gate.releaseAll() == [.scrollGestureEnd(momentum: true, x: 0, y: 0)])
        #expect(SyntheticRelease.scrollGestureEnd(momentum: true, x: 0, y: 0).b == 3 << 8, "momentum: ended")

        // New fingers touch while the last flick's momentum still coasts; then that momentum ends. The fingers are
        // still down: only they are left to end (each part apart, as the Host app keeps them).
        (gate, _, token) = session()
        #expect(phased(&gate, token, phase: 1, momentum: 0, at: ms(2)) == .allow) // began
        #expect(phased(&gate, token, phase: 3, momentum: 0, at: ms(3)) == .allow) // ended
        #expect(phased(&gate, token, phase: 0, momentum: 1, at: ms(4)) == .allow) // momentum began
        #expect(phased(&gate, token, phase: 1, momentum: 0, at: ms(5)) == .allow) // new fingers, momentum coasting
        #expect(phased(&gate, token, phase: 0, momentum: 3, at: ms(6)) == .allow) // the old momentum ends
        #expect(gate.isHeldInputOverdue(nowUS: ms(5_000)), "the new fingers are still down")
        #expect(gate.releaseAll() == [.scrollGestureEnd(momentum: false, x: 0, y: 0)])
        // Both open at once: both end, the fingers first.
        (gate, _, token) = session()
        #expect(phased(&gate, token, phase: 0, momentum: 2, at: ms(2)) == .allow) // momentum coasting
        #expect(phased(&gate, token, phase: 5, momentum: 0, at: ms(3)) == .allow) // fingers may begin
        #expect(gate.releaseAll() == [.scrollGestureEnd(momentum: false, x: 0, y: 0),
                                      .scrollGestureEnd(momentum: true, x: 0, y: 0)])

        // A gesture that ends (and its momentum too) on its own leaves nothing to end.
        (gate, _, token) = session()
        #expect(phased(&gate, token, phase: 1, momentum: 0, at: ms(2)) == .allow)
        #expect(phased(&gate, token, phase: 3, momentum: 0, at: ms(3)) == .allow)
        #expect(phased(&gate, token, phase: 0, momentum: 1, at: ms(4)) == .allow)
        #expect(phased(&gate, token, phase: 0, momentum: 3, at: ms(5)) == .allow)
        #expect(gate.releaseAll().isEmpty && !gate.isHeldInputOverdue(nowUS: ms(5_000)))
    }

    // MARK: Orphans

    @Test func upForARefusedDownIsNeverInjected() {
        var gate = HostInputLeaseGate()
        let t0 = ms(0)
        let l1 = gate.issueLease(nowUS: t0)
        _ = gate.acceptResync(DarkoInputResync(generation: 1, token: l1.token, surfacePresentedSeq: 1), nowUS: t0)
        let late = t0 + 1_000_000
        let fresh = gate.issueLease(nowUS: late)
        func input(_ stamp: DarkoInputStamp?, _ kind: UInt8, _ x: Int, _ a: Int, _ b: Int) -> HostInputDecision {
            if let stamp { gate.stageStamp(stamp) }
            return gate.evaluateInput(kind: kind, x: x, y: 7, a: a, b: b, nowUS: late)
        }
        let old = DarkoInputStamp(generation: 1, token: l1.token)
        let new = DarkoInputStamp(generation: 1, token: fresh.token)
        let newUp = DarkoInputStamp(generation: 1, token: fresh.token, isRelease: true)
        // Expired down, fresh up.
        #expect(input(old, 2, 10, 1, 0) == .drop(.expired, syntheticReleases: []))
        #expect(input(newUp, 3, 10, 1, 0) == .drop(.orphanRelease, syntheticReleases: []))
        // Expired key down, fresh key up.
        #expect(input(old, 5, 0, 0, 0) == .drop(.expired, syntheticReleases: []))
        #expect(input(newUp, 6, 0, 0, 0) == .drop(.orphanRelease, syntheticReleases: []))
        // Unstamped down, fresh up.
        #expect(input(nil, 2, 10, 1, 1) == .drop(.missingStamp, syntheticReleases: []))
        #expect(input(newUp, 3, 10, 1, 1) == .drop(.orphanRelease, syntheticReleases: []))
        // An unknown token's down, fresh up.
        #expect(input(DarkoInputStamp(generation: 1, token: 0xDEAD), 2, 10, 1, 2)
                == .drop(.unknownToken, syntheticReleases: []))
        #expect(input(newUp, 3, 10, 1, 2) == .drop(.orphanRelease, syntheticReleases: []))
        // A stamp that lies about being a release.
        #expect(input(newUp, 2, 10, 1, 0) == .drop(.mismatchedStamp, syntheticReleases: []))
        #expect(input(newUp, 3, 10, 1, 0) == .drop(.orphanRelease, syntheticReleases: []))
        // A stamp is used up by its INPUT: the next INPUT needs its own.
        #expect(input(new, 1, 10, 0, 0) == .allow)
        #expect(input(nil, 1, 11, 0, 0) == .drop(.missingStamp, syntheticReleases: []))
        // A down that is accepted gets its up; a missing stamp releases what is held, fail-safe.
        #expect(input(new, 2, 12, 1, 0) == .allow)
        #expect(input(nil, 1, 13, 0, 0) == .drop(.missingStamp,
                                                syntheticReleases: [.buttonUp(button: 0, x: 12, y: 7, clicks: 1)]))
        #expect(gate.heldButtons.isEmpty)
    }

    // MARK: Idle static desktop

    @Test @MainActor func idleStaticDesktopTapIsImmediate() {
        let sim = LeaseSim()
        sim.start()
        // Ten seconds of an unchanged desktop: no pictures at all, only the 125 ms leases.
        sim.run(toMs: 10_000)
        #expect(sim.viewer.isOpen && sim.pauses.isEmpty && sim.resyncsSent.count == 1)
        #expect(sim.host.rememberedTokenCount == HostInputLeaseGate.tokenHistory)
        sim.tap(640, 360)
        let token = sim.stamped.last?.stamp.token
        #expect(token == sim.issued.last(where: { $0.at <= ms(9_990) })?.lease.token) // the newest one received
        sim.run(toMs: 10_020)
        #expect(sim.macInputs == [.down(640, 360), .up(640, 360)] && sim.hostDrops.isEmpty)
        // Zero extra round trips: on the Mac one one-way delay after the tap.
        #expect(sim.injected.map(\.at) == [ms(10_010), ms(10_010)])
        #expect(sim.resyncsSent.count == 1)
    }

    // MARK: Generations

    @Test @MainActor func displaySwitchInvalidatesInFlightTokens() throws {
        let sim = LeaseSim()
        sim.start()
        sim.run(toMs: 0)
        sim.tap(10, 10) // in flight (10 ms one way)…
        sim.run(toMs: 5)
        #expect(sim.invalidate(.displaySwitch).isEmpty) // …when the Host switches displays
        #expect(sim.host.generation == 2 && sim.host.awaitingResync && sim.host.lastInvalidation == .displaySwitch)
        sim.run(toMs: 15)
        #expect(sim.injected.isEmpty && sim.hostDrops.map(\.reason) == [.staleGeneration, .staleGeneration])
        // The new generation's lease closed the Viewer's gate (no "Connection paused": nothing expired).
        #expect(sim.viewer.status == .closed(.generationChanged) && sim.pauses == [.generationChanged])
        #expect(!sim.viewer.isPaused)
        sim.tap(20, 20)
        #expect(sim.viewerDrops == [.down(20, 20)])
        sim.run(toMs: 40)
        // No surface of the new display yet: still closed, however many leases arrive.
        sim.run(toMs: 400)
        #expect(!sim.viewer.isOpen && sim.resyncsSent.count == 1)
        sim.paint()
        sim.run(toMs: 420) // presented at 418: the resync is on its way, and the gate waits for its ack
        #expect(!sim.viewer.isOpen && sim.resyncsSent.last?.generation == 2 && sim.host.awaitingResync)
        #expect(sim.viewer.awaitingHostConfirmation == sim.resyncsSent.last && sim.resumes == 1)
        sim.run(toMs: 430)
        #expect(sim.resyncOutcomes.last?.isAccepted == true && !sim.host.awaitingResync && !sim.viewer.isOpen)
        sim.run(toMs: 440) // the ack
        #expect(sim.viewer.isOpen && sim.resumes == 2 && sim.resumedAt.last == ms(438))
        sim.tap(30, 30)
        sim.run(toMs: 460)
        #expect(sim.macInputs == [.down(30, 30), .up(30, 30)])

        // Two window switches back to back: a resync for the middle generation is ignored; the newest one counts.
        _ = sim.invalidate(.windowSwitch)
        _ = sim.invalidate(.windowSwitch)
        #expect(sim.host.generation == 4)
        #expect(sim.host.acceptResync(DarkoInputResync(generation: 3, token: 1, surfacePresentedSeq: 9),
                                      nowUS: sim.nowUS) == .ignored(.staleGeneration))
        sim.paint()
        sim.run(toMs: 500)
        #expect(sim.viewer.isOpen && sim.resyncsSent.last?.generation == 4 && !sim.host.awaitingResync)
        #expect(sim.resyncAcksSent.last?.generation == 4)
        #expect(sim.macInputs == [.down(30, 30), .up(30, 30)])
    }

    @Test func generationAndTokenWrapSkipZero() {
        var gate = HostInputLeaseGate(generation: .max, firstToken: .max)
        #expect(gate.generation == .max)
        let a = gate.issueLease(nowUS: 1)
        let b = gate.issueLease(nowUS: 2)
        #expect(a.token == .max && b.token == 1)
        _ = gate.invalidateGeneration(reason: .wake)
        #expect(gate.generation == 1 && gate.rememberedTokenCount == 0)
        #expect(HostInputLeaseGate(generation: 0, firstToken: 0).generation == 1)
        #expect(HostInputLeaseGate(generation: 0, firstToken: 0).awaitingResync)
    }

    @Test func tokenHistoryIsBounded() {
        var gate = HostInputLeaseGate()
        let t = ms(0)
        let first = gate.issueLease(nowUS: t)
        _ = gate.acceptResync(DarkoInputResync(generation: 1, token: first.token, surfacePresentedSeq: 1), nowUS: t)
        for _ in 0 ..< 39 { _ = gate.issueLease(nowUS: t) } // tokens 1…41: the last 32 (10…41) are kept
        #expect(gate.rememberedTokenCount == 32)
        gate.stageStamp(DarkoInputStamp(generation: 1, token: 9))
        #expect(gate.evaluateInput(kind: 1, x: 0, y: 0, a: 0, b: 0, nowUS: t).dropReason == .unknownToken)
        gate.stageStamp(DarkoInputStamp(generation: 1, token: 10))
        #expect(gate.evaluateInput(kind: 1, x: 0, y: 0, a: 0, b: 0, nowUS: t) == .allow)
        gate.stageStamp(DarkoInputStamp(generation: 1, token: 42)) // never issued
        #expect(gate.evaluateInput(kind: 1, x: 0, y: 0, a: 0, b: 0, nowUS: t).dropReason == .unknownToken)
    }

    @Test func resyncRules() throws {
        var gate = HostInputLeaseGate()
        let t0 = ms(0)
        let l1 = gate.issueLease(nowUS: t0)
        // Before the first resync nothing is admitted, even on a fresh token.
        gate.stageStamp(DarkoInputStamp(generation: 1, token: l1.token))
        #expect(gate.evaluateInput(kind: 2, x: 1, y: 1, a: 1, b: 0, nowUS: t0) == .drop(.awaitingResync,
                                                                                       syntheticReleases: []))
        #expect(gate.acceptResync(DarkoInputResync(generation: 1, token: l1.token, surfacePresentedSeq: 0),
                                  nowUS: t0) == .ignored(.noSurface))
        #expect(gate.awaitingResync)
        // A resync on a token that aged out moves the generation on, so the Viewer resyncs on a usable one.
        let stale = gate.acceptResync(DarkoInputResync(generation: 1, token: l1.token, surfacePresentedSeq: 3),
                                      nowUS: t0 + 1_000_000)
        guard case let .restarted(lease, releases) = stale else {
            Issue.record("expected restarted, got \(stale)")
            return
        }
        #expect(lease.generation == 2 && releases.isEmpty && gate.awaitingResync
                && gate.lastInvalidation == .staleResync)
        #expect(stale.ack == nil, "no INPUT_RESYNC_ACK: the Viewer stays closed and resyncs on generation 2")
        #expect(gate.acceptResync(DarkoInputResync(generation: 1, token: l1.token, surfacePresentedSeq: 3),
                                  nowUS: t0 + 1_001_000).ack == nil) // ignored: no ack either
        let ok = gate.acceptResync(DarkoInputResync(generation: 2, token: lease.token, surfacePresentedSeq: 4),
                                   nowUS: t0 + 1_010_000)
        #expect(ok.isAccepted && ok.lease?.generation == 2 && !gate.awaitingResync)
        #expect(ok.ack == DarkoInputResyncAck(generation: 2, echoedToken: lease.token, surfacePresentedSeq: 4))
        // A resync after a same-generation pause lets go of whatever the session still held (the Viewer cleared its
        // own state when it paused).
        let l = try #require(ok.lease)
        gate.stageStamp(DarkoInputStamp(generation: 2, token: l.token))
        #expect(gate.evaluateInput(kind: 5, x: 56, y: 0, a: 0, b: 0, nowUS: t0 + 1_020_000) == .allow)
        let again = gate.acceptResync(DarkoInputResync(generation: 2, token: l.token, surfacePresentedSeq: 5),
                                      nowUS: t0 + 1_030_000)
        #expect(again.isAccepted && again.syntheticReleases == [.keyUp(keyCode: 56)] && gate.heldKeys.isEmpty)
    }

    // MARK: Menu press freshness (MENUBAR_INVOKE's stamp)

    /// `isLeaseFresh` is the INPUT gate's own token rule, read-only: not before the first resync, only the current
    /// generation (u32 on the menu wire; past u16 or 0 never), a token still remembered, within its admission limit
    /// (age limit + transit headroom) from issue by the Host's clock. It changes nothing: no echo noted, nothing
    /// released.
    @Test func leaseFreshnessForMenuPresses() throws {
        var gate = HostInputLeaseGate(heartbeatMs: 125)
        let t0 = ms(0)
        let first = gate.issueLease(nowUS: t0)
        #expect(!gate.isLeaseFresh(generation: 1, token: first.token, nowUS: t0), "awaiting the first resync")
        let accepted = gate.acceptResync(DarkoInputResync(generation: 1, token: first.token, surfacePresentedSeq: 1),
                                         nowUS: t0)
        let l = try #require(accepted.lease)
        #expect(accepted.isAccepted && !gate.awaitingResync)

        #expect(gate.isLeaseFresh(generation: 1, token: l.token, nowUS: t0 + 1000))
        #expect(gate.isLeaseFresh(generation: 1, token: first.token, nowUS: t0 + 1000), "an older, still-young token")
        let limitUS = l.maxAgeUS + UInt64(HostInputLeaseGate.transitHeadroomMs) * 1000
        #expect(gate.isLeaseFresh(generation: 1, token: l.token, nowUS: t0 + l.maxAgeUS), "past the age limit: in transit")
        #expect(gate.isLeaseFresh(generation: 1, token: l.token, nowUS: t0 + limitUS), "the admission limit itself")
        #expect(!gate.isLeaseFresh(generation: 1, token: l.token, nowUS: t0 + limitUS + 1), "aged out")
        #expect(!gate.isLeaseFresh(generation: 1, token: 999, nowUS: t0 + 1000), "never issued")
        #expect(!gate.isLeaseFresh(generation: 2, token: l.token, nowUS: t0 + 1000), "another generation")
        #expect(!gate.isLeaseFresh(generation: 0, token: 0, nowUS: t0 + 1000), "unstamped")
        #expect(!gate.isLeaseFresh(generation: 0x1_0001, token: l.token, nowUS: t0 + 1000), "past u16: not truncated")

        // Read-only: the echo the watchdog lives on is untouched, as is what the session holds.
        gate.stageStamp(DarkoInputStamp(generation: 1, token: l.token))
        #expect(gate.evaluateInput(kind: DarkoInputKind.buttonDown, x: 5, y: 5, a: 1, b: 0, nowUS: t0 + 2000) == .allow)
        let echo = gate.lastViewerEchoUS
        #expect(gate.isLeaseFresh(generation: 1, token: l.token, nowUS: t0 + 3000))
        #expect(gate.lastViewerEchoUS == echo && gate.heldButtons == [0] && gate.generation == 1)

        // An invalidation (a display switch, a blackout) makes every outstanding token stale at once, and the new
        // generation's are not fresh until the Viewer resyncs on it.
        _ = gate.invalidateGeneration(reason: .displaySwitch)
        #expect(!gate.isLeaseFresh(generation: 1, token: l.token, nowUS: t0 + 3000))
        let next = gate.issueLease(nowUS: t0 + 3000)
        #expect(!gate.isLeaseFresh(generation: 2, token: next.token, nowUS: t0 + 3000), "awaiting resync")
    }

    /// Sol: a button number outside 0–2 is held as the left button, as the Host posts it, so the release the lease
    /// makes for it names a button the Host holds and lets go of; its own up, under any number the Host reads as left,
    /// matches the press.
    @Test func anOutOfRangeButtonIsHeldAsTheLeftButton() throws {
        var gate = HostInputLeaseGate(heartbeatMs: 125)
        let t0 = ms(0)
        let first = gate.issueLease(nowUS: t0)
        let accepted = gate.acceptResync(DarkoInputResync(generation: 1, token: first.token, surfacePresentedSeq: 1),
                                         nowUS: t0)
        let l = try #require(accepted.lease)
        gate.stageStamp(DarkoInputStamp(generation: 1, token: l.token))
        #expect(gate.evaluateInput(kind: DarkoInputKind.buttonDown, x: 5, y: 6, a: 1, b: 7, nowUS: t0 + 10) == .allow)
        #expect(gate.heldButtons == [0], "held as the left button the Host pressed")
        #expect(gate.releaseAll() == [SyntheticRelease.buttonUp(button: 0, x: 5, y: 6, clicks: 1)])
        gate.stageStamp(DarkoInputStamp(generation: 1, token: l.token))
        #expect(gate.evaluateInput(kind: DarkoInputKind.buttonDown, x: 5, y: 6, a: 1, b: -3, nowUS: t0 + 20) == .allow)
        gate.stageStamp(DarkoInputStamp(generation: 1, token: l.token, isRelease: true))
        #expect(gate.evaluateInput(kind: DarkoInputKind.buttonUp, x: 5, y: 6, a: 1, b: 9, nowUS: t0 + 30) == .allow,
                "its up under another out-of-range number is the left button's")
        #expect(gate.heldButtons.isEmpty)
        #expect([0, 1, 2, 3, -1, 255].map(HostInputLeaseGate.button) == [0, 1, 2, 0, 0, 0])
    }

    /// A Host whose engine queue handles what arrived later than it arrived (a slow encode tick): the watchdog's look
    /// is read-only, an echo judged at an earlier arrival never moves the last echo back, a resync is judged at its
    /// arrival and answered with a lease issued when it is sent, and a press admitted at receipt may still be made
    /// after the Host's own walk while the generation stands and the echoes keep coming.
    @Test func arrivalJudgementAndLiveGeneration() throws {
        var gate = HostInputLeaseGate(heartbeatMs: 125)
        let t0 = ms(0)
        let first = gate.issueLease(nowUS: t0)
        #expect(!gate.isLeaseLive(generation: 1, nowUS: t0), "awaiting the first resync")
        let accepted = gate.acceptResync(DarkoInputResync(generation: 1, token: first.token, surfacePresentedSeq: 1),
                                         nowUS: t0)
        let l = try #require(accepted.lease)
        let maxAgeUS = UInt64(gate.maxAgeMs) * 1000
        #expect(!gate.isHeldInputOverdue(nowUS: t0 + 10 * maxAgeUS), "nothing held")

        gate.stageStamp(DarkoInputStamp(generation: 1, token: l.token))
        let down = gate.evaluateInput(kind: DarkoInputKind.buttonDown, x: 5, y: 5, a: 1, b: 0, nowUS: t0 + 10)
        #expect(down == .allow)
        #expect(!gate.isHeldInputOverdue(nowUS: t0 + 10 + maxAgeUS))
        #expect(gate.isHeldInputOverdue(nowUS: t0 + 10 + maxAgeUS + 1))
        #expect(gate.heldButtons == [0] && gate.generation == 1 && !gate.awaitingResync, "the look changes nothing")

        // Echoes: one judged at a later arrival, then one at an earlier arrival (handled after it) changes nothing.
        let ack = DarkoInputLeaseAck(echoing: l)
        let later = gate.noteLeaseAck(ack, nowUS: t0 + 200)
        let earlier = gate.noteLeaseAck(ack, nowUS: t0 + 150)
        #expect(later && earlier)
        #expect(gate.lastViewerEchoUS == t0 + 200, "never moves back")

        // Live: the generation and the echoes, whatever the stamp's own age.
        #expect(gate.isLeaseLive(generation: 1, nowUS: t0 + 200 + maxAgeUS))
        #expect(!gate.isLeaseLive(generation: 1, nowUS: t0 + 200 + maxAgeUS + 1), "the link went silent")
        #expect(!gate.isLeaseLive(generation: 2, nowUS: t0 + 300), "another generation")
        #expect(!gate.isLeaseLive(generation: 0x1_0001, nowUS: t0 + 300), "past u16: not truncated")
        #expect(!gate.isLeaseFresh(generation: 1, token: l.token, nowUS: t0 + 200 + maxAgeUS + 300_000))
        #expect(gate.isLeaseLive(generation: 1, nowUS: t0 + 200 + maxAgeUS), "aged stamp, live link")

        // A resync that arrived young but is handled 700 ms later (past the 600 ms admission limit): judged at its
        // arrival, answered with a lease issued at the handling. Judged at the handling, it would restart.
        _ = gate.invalidateGeneration(reason: .displaySwitch)
        #expect(!gate.isLeaseLive(generation: 2, nowUS: t0 + 300), "awaiting resync")
        let g2 = gate.issueLease(nowUS: t0 + 1_000)
        let resync = DarkoInputResync(generation: 2, token: g2.token, surfacePresentedSeq: 2)
        let handledUS = t0 + 1_000 + 700_000
        var late = gate
        let judgedLate = late.acceptResync(resync, nowUS: handledUS)
        #expect(!judgedLate.isAccepted)
        let outcome = gate.acceptResync(resync, nowUS: t0 + 1_100, issuingAtUS: handledUS)
        let answer = try #require(outcome.lease)
        #expect(outcome.isAccepted && gate.lastViewerEchoUS == t0 + 1_100)
        let admissionUS = answer.maxAgeUS + UInt64(HostInputLeaseGate.transitHeadroomMs) * 1000
        #expect(gate.isLeaseFresh(generation: 2, token: answer.token, nowUS: handledUS + admissionUS),
                "issued when sent")
        #expect(!gate.isLeaseFresh(generation: 2, token: answer.token, nowUS: handledUS + admissionUS + 1))
        // An issue time before the arrival is never used.
        var early = gate
        _ = early.invalidateGeneration(reason: .wake)
        let g3 = early.issueLease(nowUS: handledUS)
        let back = early.acceptResync(DarkoInputResync(generation: 3, token: g3.token, surfacePresentedSeq: 3),
                                      nowUS: handledUS + 10, issuingAtUS: t0)
        let backLease = try #require(back.lease)
        #expect(early.isLeaseFresh(generation: 3, token: backLease.token, nowUS: handledUS + 10 + admissionUS))
    }

    /// The Viewer stamps a menu press with `freshLease`: the newest lease while the gate is open; nil while closed,
    /// and an aged-out lease closes the gate right there ("Connection paused"), as an input would.
    @Test @MainActor func viewerFreshLeaseForMenuPresses() {
        let v = ViewerInputLeaseState()
        var paused: [ViewerInputPauseReason] = []
        var resyncs: [DarkoInputResync] = []
        v.onPaused = { paused.append($0) }
        v.onNeedsResync = { resyncs.append($0) }
        let t0 = ms(0)
        #expect(v.freshLease(nowUS: t0) == nil, "no lease yet")
        let l1 = lease(1, 10)
        v.receiveLease(l1, nowUS: t0)
        #expect(v.freshLease(nowUS: t0) == nil, "a lease alone doesn't open the gate")
        v.noteSurfacePresented(seq: 1, nowUS: t0 + 1000)
        let resync = resyncs.last
        #expect(resync != nil && v.freshLease(nowUS: t0 + 1000) == nil, "waiting for the Host's ack")
        if let resync { v.receiveResyncAck(DarkoInputResyncAck(acking: resync), nowUS: t0 + 2000) }
        #expect(v.isOpen && v.freshLease(nowUS: t0 + 2000) == l1)
        let l2 = lease(1, 11)
        v.receiveLease(l2, nowUS: t0 + 100_000)
        #expect(v.freshLease(nowUS: t0 + 100_000) == l2, "the newest lease")
        #expect(paused.isEmpty)
        #expect(v.freshLease(nowUS: t0 + 100_000 + l2.maxAgeUS + 1) == nil, "aged out")
        #expect(paused == [.leaseExpired] && v.isPaused)
    }

    // MARK: One-way loss

    @Test @MainActor func oneWayLossTowardViewer() {
        let sim = LeaseSim()
        sim.start()
        sim.run(toMs: -50)
        sim.send(.down(100, 100))
        sim.run(toMs: -30)
        sim.send(.move(120, 130))
        sim.run(toMs: -10)
        #expect(sim.macInputs == [.down(100, 100), .move(120, 130)])
        // Leases stop reaching the Viewer, so it echoes nothing; its own messages still reach the Host promptly.
        sim.blackoutToViewer = ms(0) ..< ms(2000)
        sim.run(toMs: 500)
        // The Host's last word from the Viewer was the move at -20: at the 375 ms heartbeat, past the age limit with
        // the button down, the Host lets go of it itself, at the last accepted pointer, and moves the generation on.
        #expect(sim.watchdogFirings.map(\.at) == [ms(375)] && sim.watchdogFirings.first?.releases == [.up(120, 130)])
        #expect(sim.host.heldButtons.isEmpty && sim.host.generation == 2)
        #expect(sim.viewer.isPaused)
        sim.send(.move(400, 400)) // dropped by the Viewer
        sim.send(.up(400, 400)) // let through on the old stamp; refused (old generation), nothing more let go of
        sim.run(toMs: 520)
        #expect(sim.viewerDrops == [.move(400, 400)])
        #expect(sim.macInputs == [.down(100, 100), .move(120, 130), .up(120, 130)]) // at the last accepted pointer
        #expect(sim.hostDrops.map(\.reason) == [.staleGeneration] && sim.host.heldButtons.isEmpty)
        sim.tap(5, 5)
        sim.run(toMs: 2000)
        sim.paint()
        sim.run(toMs: 2040)
        #expect(sim.viewer.isOpen && sim.resyncOutcomes.last?.isAccepted == true)
        #expect(sim.resyncsSent.last?.generation == 2)
        sim.tap(7, 7)
        sim.run(toMs: 2060)
        #expect(Array(sim.macInputs.suffix(2)) == [.down(7, 7), .up(7, 7)])
        #expect(!sim.macInputs.contains(.down(5, 5)))
    }

    @Test @MainActor func oneWayLossTowardHost() {
        let sim = LeaseSim()
        sim.start()
        // The Viewer keeps getting leases (its gate stays open) but nothing it sends arrives for 2 s.
        sim.blackoutToHost = ms(0) ..< ms(2000)
        sim.run(toMs: 500)
        sim.tap(1, 1)
        sim.run(toMs: 1000)
        sim.tap(2, 2)
        sim.run(toMs: 1900)
        sim.tap(3, 3) // made 110 ms before the link heals
        #expect(sim.viewer.isOpen && sim.viewerDrops.isEmpty && sim.pauses.isEmpty)
        sim.run(toMs: 2020)
        // Only what is older than the age limit by the Host's clock is refused; the last tap is young enough.
        #expect(sim.hostDrops.map(\.reason) == [.expired, .expired, .expired, .expired])
        #expect(sim.macInputs == [.down(3, 3), .up(3, 3)])
    }

    // MARK: Viewer

    @Test @MainActor func viewerGateRules() throws {
        let v = ViewerInputLeaseState()
        var paused: [ViewerInputPauseReason] = []
        var resyncs: [DarkoInputResync] = []
        var resumed = 0
        v.onPaused = { paused.append($0) }
        v.onNeedsResync = { resyncs.append($0) }
        v.onResumed = { resumed += 1 }
        let t0 = ms(0)
        #expect(v.status == .closed(.awaitingFirstLease))
        #expect(v.prepareInput(kind: 2, nowUS: t0) == .drop && v.prepareInput(kind: 3, nowUS: t0) == .drop)

        // A surface presented before any fresh lease doesn't count.
        v.noteSurfacePresented(seq: 1, nowUS: t0)
        v.receiveLease(lease(1, 1), nowUS: t0)
        #expect(!v.isOpen && resyncs.isEmpty)
        v.noteSurfacePresented(seq: 0, nowUS: t0 + 1000) // ignored
        #expect(!v.isOpen)
        v.noteSurfacePresented(seq: 2, nowUS: t0 + 2000)
        let r1 = DarkoInputResync(generation: 1, token: 1, surfacePresentedSeq: 2)
        // The resync goes out; the gate stays closed (nothing stamped but ups) until the Host acknowledges it.
        #expect(!v.isOpen && resyncs == [r1] && v.awaitingHostConfirmation == r1 && resumed == 0 && paused.isEmpty)
        #expect(v.prepareInput(kind: 2, nowUS: t0 + 2500) == .drop)
        #expect(v.receiveResyncAck(DarkoInputResyncAck(acking: r1), nowUS: t0 + 2900))
        #expect(v.isOpen && v.awaitingHostConfirmation == nil && resumed == 1 && paused.isEmpty)
        #expect(v.prepareInput(kind: 2, nowUS: t0 + 3000) == .stamp(DarkoInputStamp(generation: 1, token: 1)))
        #expect(v.prepareInput(kind: 6 | DarkoInputKind.agentFlag, nowUS: t0 + 3000)
                == .stamp(DarkoInputStamp(generation: 1, token: 1, isRelease: true)))
        v.receiveLease(lease(1, 2), nowUS: t0 + 125_000)
        #expect(v.prepareInput(kind: 7, nowUS: t0 + 400_000).stamp?.token == 2) // 275 ms old: fine

        // The lease ages out with nobody touching anything: the poll shows the pause, once.
        #expect(!v.pollExpiry(nowUS: t0 + 475_000)) // exactly maxAge: still fresh
        #expect(v.pollExpiry(nowUS: t0 + 475_001))
        #expect(v.pollExpiry(nowUS: t0 + 600_000) && paused == [.leaseExpired])
        // Paused: presses, moves, scrolls and key downs are dropped; ups go out on the last stamp.
        for kind: UInt8 in [1, 2, 4, 5, 7, 8] { #expect(v.prepareInput(kind: kind, nowUS: t0 + 700_000) == .drop) }
        #expect(v.prepareInput(kind: 3, nowUS: t0 + 700_000)
                == .stamp(DarkoInputStamp(generation: 1, token: 2, isRelease: true)))

        // A fresh lease alone doesn't reopen; a surface presented after it does, with that lease's token.
        v.receiveLease(lease(1, 30), nowUS: t0 + 3_000_000)
        #expect(v.isPaused && v.prepareInput(kind: 2, nowUS: t0 + 3_000_000) == .drop)
        v.receiveLease(lease(1, 31), nowUS: t0 + 3_001_000)
        v.noteSurfacePresented(seq: 9, nowUS: t0 + 3_010_000)
        let r2 = DarkoInputResync(generation: 1, token: 31, surfacePresentedSeq: 9)
        #expect(!v.isOpen && v.isPaused && resyncs.last == r2 && v.awaitingHostConfirmation == r2)
        #expect(v.receiveResyncAck(DarkoInputResyncAck(acking: r2), nowUS: t0 + 3_030_000))
        #expect(v.isOpen && resumed == 2 && paused == [.leaseExpired])

        // A generation bump closes at once (not "paused") and needs the new surface.
        v.receiveLease(lease(2, 40), nowUS: t0 + 3_100_000)
        #expect(v.status == .closed(.generationChanged) && !v.isPaused && paused == [.leaseExpired, .generationChanged])
        #expect(v.prepareInput(kind: 3, nowUS: t0 + 3_100_000).stamp?.generation == 2)
        // The lease runs out before the surface shows: now it is a pause, and a new lease is needed first.
        #expect(v.pollExpiry(nowUS: t0 + 3_500_000) && paused.last == .leaseExpired)
        v.noteSurfacePresented(seq: 10, nowUS: t0 + 3_600_000)
        #expect(!v.isOpen)
        v.receiveLease(lease(2, 41), nowUS: t0 + 3_700_000)
        #expect(!v.isOpen)
        v.noteSurfacePresented(seq: 11, nowUS: t0 + 3_710_000)
        let r3 = DarkoInputResync(generation: 2, token: 41, surfacePresentedSeq: 11)
        #expect(!v.isOpen && resyncs.last == r3)
        #expect(v.receiveResyncAck(DarkoInputResyncAck(acking: r3), nowUS: t0 + 3_720_000) && v.isOpen)
        #expect(resyncs.count == 3 && resumed == 3)

        // A lease that arrives long after the last one, with nobody having polled, still counts as a recovery.
        v.receiveLease(lease(2, 50), nowUS: t0 + 9_000_000)
        #expect(v.isPaused && paused.last == .leaseExpired)
        v.noteSurfacePresented(seq: 12, nowUS: t0 + 9_005_000)
        #expect(!v.isOpen && resyncs.last?.token == 50)
        #expect(v.receiveResyncAck(DarkoInputResyncAck(generation: 2, echoedToken: 50, surfacePresentedSeq: 12),
                                   nowUS: t0 + 9_006_000))
        #expect(v.isOpen && resumed == 4)

        // A new connection starts over.
        v.reset()
        #expect(v.status == .closed(.awaitingFirstLease) && v.lease == nil && paused.last == .awaitingFirstLease)
        #expect(v.prepareInput(kind: 3, nowUS: t0 + 9_010_000) == .drop)
    }

    // MARK: The first lease (Wave 10C)

    /// Carbon, at connect: the first lease aged out while the session window was being made (~450 ms of main thread),
    /// and the gate turned that into "Connection paused" and started over (a new lease, a surface, a round trip):
    /// 1,087 ms to the first input. Before the gate has opened once there is no pause: the lease and surface already
    /// in hand count, and the next lease, a heartbeat later, carries the resync.
    @Test @MainActor func firstLeaseNeverExpiresBeforeTheGateOpens() {
        let v = ViewerInputLeaseState()
        var paused: [ViewerInputPauseReason] = []
        var resyncs: [DarkoInputResync] = []
        v.onPaused = { paused.append($0) }
        v.onNeedsResync = { resyncs.append($0) }
        let t0 = ms(0)
        v.receiveLease(lease(1, 1), nowUS: t0)
        // The window takes 450 ms of main thread; the lease (350 ms limit) ages out meanwhile.
        #expect(!v.pollExpiry(nowUS: t0 + 450_000), "no pause before the gate has ever opened")
        #expect(v.status == .closed(.awaitingFirstLease) && !v.isPaused && paused.isEmpty && v.recovery == nil)
        #expect(v.prepareInput(kind: 2, nowUS: t0 + 450_000) == .drop, "still closed")
        // The first picture: a surface, but no resync goes on an aged lease.
        v.noteSurfacePresented(seq: 1, nowUS: t0 + 460_000)
        #expect(resyncs.isEmpty && v.awaitingHostConfirmation == nil)
        // The next lease carries it at once: the surface after the first lease still counts.
        v.receiveLease(lease(1, 5), nowUS: t0 + 500_000)
        let r = DarkoInputResync(generation: 1, token: 5, surfacePresentedSeq: 1)
        #expect(resyncs == [r] && paused.isEmpty)
        #expect(v.receiveResyncAck(DarkoInputResyncAck(acking: r), nowUS: t0 + 560_000))
        #expect(v.isOpen && paused.isEmpty && v.recovery == nil, "opened without ever pausing")
        // Once it has opened, an aged lease is a pause as always.
        #expect(v.pollExpiry(nowUS: t0 + 900_000) && paused == [.leaseExpired])
    }

    /// The first resync's lease ages out before its ack: the wait is kept, since the Host answers a resync of its
    /// generation either way (a fresh lease and the ack, or a new generation's lease), and the ack reopens the gate.
    @Test @MainActor func firstResyncWaitOutlivesAnAgedLease() {
        let v = ViewerInputLeaseState()
        var paused: [ViewerInputPauseReason] = []
        var resyncs: [DarkoInputResync] = []
        v.onPaused = { paused.append($0) }
        v.onNeedsResync = { resyncs.append($0) }
        let t0 = ms(0)
        v.receiveLease(lease(1, 1), nowUS: t0)
        v.noteSurfacePresented(seq: 1, nowUS: t0 + 10_000)
        let r1 = DarkoInputResync(generation: 1, token: 1, surfacePresentedSeq: 1)
        #expect(resyncs == [r1] && v.awaitingHostConfirmation == r1)
        #expect(!v.pollExpiry(nowUS: t0 + 400_000) && v.awaitingHostConfirmation == r1, "the wait is kept")
        // The Host's answer: its fresh lease, then the ack.
        v.receiveLease(lease(1, 4), nowUS: t0 + 420_000)
        #expect(v.receiveResyncAck(DarkoInputResyncAck(acking: r1), nowUS: t0 + 421_000))
        #expect(v.isOpen && resyncs == [r1] && paused.isEmpty)

        // A new generation instead (the Host found the token aged): resync on it, no pause either.
        let w = ViewerInputLeaseState()
        var wPaused: [ViewerInputPauseReason] = []
        var wResyncs: [DarkoInputResync] = []
        w.onPaused = { wPaused.append($0) }
        w.onNeedsResync = { wResyncs.append($0) }
        w.receiveLease(lease(1, 1), nowUS: t0)
        w.noteSurfacePresented(seq: 1, nowUS: t0 + 10_000)
        #expect(!w.pollExpiry(nowUS: t0 + 800_000))
        w.receiveLease(lease(2, 9), nowUS: t0 + 820_000)
        #expect(w.awaitingHostConfirmation == nil && wResyncs.count == 1 && wPaused.isEmpty)
        w.noteSurfacePresented(seq: 2, nowUS: t0 + 830_000)
        let r2 = DarkoInputResync(generation: 2, token: 9, surfacePresentedSeq: 2)
        #expect(wResyncs.last == r2)
        #expect(w.receiveResyncAck(DarkoInputResyncAck(acking: r2), nowUS: t0 + 840_000) && w.isOpen)
        #expect(wPaused.isEmpty)
    }

    /// Sol: main gets to the first resync's ack after the lease it rode on aged out (a session window being made).
    /// The Host has the Viewer resynced and answers a resync once: refusing the ack and still waiting for it wedged
    /// the gate for the whole generation, every later lease only keeping the wait. The ack ends the wait instead, and
    /// the generation's next lease (a heartbeat later) opens the gate, with no second resync.
    @Test @MainActor func aLateFirstResyncAckNeverWedgesTheGate() throws {
        let t0 = ms(0)
        let v = ViewerInputLeaseState()
        var paused: [ViewerInputPauseReason] = []
        var resyncs: [DarkoInputResync] = []
        var resumed = 0
        v.onPaused = { paused.append($0) }
        v.onNeedsResync = { resyncs.append($0) }
        v.onResumed = { resumed += 1 }
        v.receiveLease(lease(1, 1), nowUS: t0)
        v.noteSurfacePresented(seq: 1, nowUS: t0 + 10_000)
        let r1 = DarkoInputResync(generation: 1, token: 1, surfacePresentedSeq: 1)
        #expect(resyncs == [r1])
        // The Host's answer: its fresh lease, then the ack; main takes both in 400 ms late (the lease, 350 ms, aged).
        v.receiveLease(lease(1, 4), nowUS: t0 + 20_000)
        #expect(!v.receiveResyncAck(DarkoInputResyncAck(acking: r1), nowUS: t0 + 420_000), "not on an aged lease")
        #expect(!v.isOpen && v.awaitingHostConfirmation == nil && paused.isEmpty)
        #expect(v.prepareInput(kind: 2, nowUS: t0 + 420_000) == .drop)
        // The next heartbeat of the generation opens the gate: no second resync, no pause.
        v.receiveLease(lease(1, 5), nowUS: t0 + 430_000)
        #expect(v.isOpen && resumed == 1 && resyncs == [r1] && paused.isEmpty)
        #expect(v.prepareInput(kind: 2, nowUS: t0 + 431_000) == .stamp(DarkoInputStamp(generation: 1, token: 5)))
        // Once open, an aged lease is a pause as always.
        #expect(v.pollExpiry(nowUS: t0 + 800_000) && paused == [.leaseExpired])

        // The Host moved to a new generation instead: the late ack opens nothing; the new generation resyncs.
        let w = ViewerInputLeaseState()
        var wResyncs: [DarkoInputResync] = []
        var wResumed = 0
        w.onNeedsResync = { wResyncs.append($0) }
        w.onResumed = { wResumed += 1 }
        w.receiveLease(lease(1, 1), nowUS: t0)
        w.noteSurfacePresented(seq: 1, nowUS: t0 + 10_000)
        let w1 = try #require(wResyncs.first)
        #expect(!w.receiveResyncAck(DarkoInputResyncAck(acking: w1), nowUS: t0 + 420_000))
        w.receiveLease(lease(2, 9), nowUS: t0 + 430_000)
        #expect(!w.isOpen && wResumed == 0 && wResyncs == [w1], "another generation's lease opens nothing")
        w.noteSurfacePresented(seq: 2, nowUS: t0 + 440_000)
        let w2 = DarkoInputResync(generation: 2, token: 9, surfacePresentedSeq: 2)
        #expect(wResyncs == [w1, w2])
        #expect(w.receiveResyncAck(DarkoInputResyncAck(acking: w2), nowUS: t0 + 450_000) && w.isOpen && wResumed == 1)

        // An ack of no resync awaited is never latched: a later lease opens nothing.
        let x = ViewerInputLeaseState()
        var xResyncs: [DarkoInputResync] = []
        x.onNeedsResync = { xResyncs.append($0) }
        x.receiveLease(lease(1, 1), nowUS: t0)
        #expect(!x.receiveResyncAck(DarkoInputResyncAck(acking: DarkoInputResync(generation: 1, token: 1,
                                                                                  surfacePresentedSeq: 7)),
                                    nowUS: t0 + 420_000))
        x.receiveLease(lease(1, 2), nowUS: t0 + 430_000)
        #expect(!x.isOpen && xResyncs.isEmpty)
    }

    // MARK: Astra's live recovery race (INPUT_RESYNC_ACK)

    /// Astra, Mac Studio over Tailscale: the Viewer's first INPUT_RESYNC after a blackout carried a token that aged out
    /// on its slow way to the Host. The Viewer used to reopen as it sent it: a click 5 ms later was refused
    /// (staleGeneration) and it paused again 160 ms after. Now it stays closed until the Host acknowledges a resync,
    /// and the first click after `onResumed` is admitted exactly once.
    @Test @MainActor func astraExpiredResyncTokenKeepsGateClosedUntilAcked() throws {
        let sim = LeaseSim()
        sim.start()
        #expect(sim.viewer.isOpen && sim.resumes == 1)
        // A 3 s blackout both ways; the outbound direction (Viewer → Host) stays slow 700 ms longer.
        sim.blackoutToViewer = ms(0) ..< ms(3000)
        sim.blackoutToHost = ms(0) ..< ms(3700)
        sim.run(toMs: 400)
        #expect(sim.viewer.isPaused && sim.pauses == [.leaseExpired])
        sim.run(toMs: 3000)
        let recovery = try #require(sim.issued.last)
        #expect(recovery.at == ms(3000) && recovery.lease.generation == 1)
        sim.paint()

        // 3018: the fresh lease (3010) and a presented surface: INPUT_RESYNC on the 3000 token.
        sim.run(toMs: 3018)
        let first = try #require(sim.resyncsSent.last)
        #expect(sim.resyncsSent.count == 2 && first.generation == 1 && first.token == recovery.lease.token)
        #expect(!sim.viewer.isOpen && sim.viewer.isPaused && sim.viewer.awaitingHostConfirmation == first)
        #expect(sim.resumes == 1, "onResumed must wait for the Host")
        // The click 5 ms later is dropped right here, never sent to be refused by the Host.
        sim.run(toMs: 3023)
        sim.send(.down(11, 22))
        #expect(sim.viewerDrops == [.down(11, 22)])

        // Leases keep reaching the Viewer (it stays fresh and waits, sending nothing more).
        sim.run(toMs: 3700)
        #expect(!sim.viewer.isOpen && sim.viewer.awaitingHostConfirmation == first)
        #expect(sim.resyncsSent.count == 2 && sim.resumes == 1 && sim.pauses == [.leaseExpired])

        // 3710: the resync lands 710 ms after its token was issued, past the 600 ms admission limit (350 ms age
        // limit + 250 ms transit headroom). The Host moves to generation 2 and sends its lease, with no
        // INPUT_RESYNC_ACK.
        sim.run(toMs: 3710)
        let restarted = try #require(sim.resyncOutcomes.last)
        guard case .restarted = restarted else {
            Issue.record("expected restarted, got \(restarted)")
            return
        }
        #expect(sim.host.generation == 2 && sim.host.awaitingResync && sim.resyncAcksSent.count == 1)

        // 3720: generation 2's lease ends the wait, still closed ("Connection paused" stays up).
        sim.run(toMs: 3720)
        #expect(sim.viewer.lease?.generation == 2 && sim.viewer.awaitingHostConfirmation == nil)
        #expect(!sim.viewer.isOpen && sim.viewer.isPaused && sim.resumes == 1)
        // A late ack for the first resync would change nothing either.
        #expect(!sim.viewer.receiveResyncAck(DarkoInputResyncAck(acking: first), nowUS: sim.nowUS))

        // The unchanged desktop's checkpoint (the engine's second lease after the pause): resync on generation 2.
        sim.paint()
        sim.run(toMs: 3738)
        let second = try #require(sim.resyncsSent.last)
        #expect(sim.resyncsSent.count == 3 && second.generation == 2 && !sim.viewer.isOpen)

        // 3748: accepted; a fresh lease and the correlated INPUT_RESYNC_ACK reach the Viewer at 3758.
        sim.run(toMs: 3758)
        #expect(sim.resyncOutcomes.last?.isAccepted == true)
        #expect(sim.resyncAcksSent.last == DarkoInputResyncAck(generation: 2, echoedToken: second.token,
                                                               surfacePresentedSeq: second.surfacePresentedSeq))
        let resumedAt = try #require(sim.resumedAt.last)
        #expect(sim.viewer.isOpen && sim.resumes == 2 && resumedAt == ms(3758))

        // A click 5 ms after onResumed: stamped in generation 2, admitted exactly once.
        sim.run(toUS: resumedAt + 5000)
        sim.tap(300, 400)
        #expect(sim.stamped.suffix(2).allSatisfy { $0.stamp.generation == 2 })
        sim.run(toMs: 3800)
        #expect(sim.macInputs == [.down(300, 400), .up(300, 400)])
        #expect(sim.hostDrops.isEmpty, "no staleGeneration (nor any other refusal)")
        #expect(sim.pauses == [.leaseExpired])
    }

    @Test @MainActor func supersededResyncAcksNeverOpenTheGate() {
        let v = ViewerInputLeaseState()
        var resyncs: [DarkoInputResync] = []
        var resumed = 0
        v.onNeedsResync = { resyncs.append($0) }
        v.onResumed = { resumed += 1 }
        let t0 = ms(0)
        v.receiveLease(lease(1, 1), nowUS: t0)
        v.noteSurfacePresented(seq: 1, nowUS: t0 + 1000)
        let r1 = DarkoInputResync(generation: 1, token: 1, surfacePresentedSeq: 1)
        #expect(resyncs == [r1] && v.awaitingHostConfirmation == r1)
        // While it waits, more leases and surfaces of the same generation send nothing more.
        v.receiveLease(lease(1, 2), nowUS: t0 + 125_000)
        v.noteSurfacePresented(seq: 2, nowUS: t0 + 130_000)
        #expect(resyncs == [r1] && v.awaitingHostConfirmation == r1 && !v.isOpen)
        // An ack that echoes anything else is ignored: another token, another surface, another generation.
        for ack in [DarkoInputResyncAck(generation: 1, echoedToken: 2, surfacePresentedSeq: 1),
                    DarkoInputResyncAck(generation: 1, echoedToken: 1, surfacePresentedSeq: 2),
                    DarkoInputResyncAck(generation: 2, echoedToken: 1, surfacePresentedSeq: 1)] {
            #expect(!v.receiveResyncAck(ack, nowUS: t0 + 140_000))
        }
        #expect(!v.isOpen && resumed == 0)

        // The Host moved to generation 2 (it restarted on r1's aged-out token): r1's ack, however it turns up, never
        // opens generation 2.
        v.receiveLease(lease(2, 10), nowUS: t0 + 200_000)
        #expect(v.awaitingHostConfirmation == nil && !v.isOpen && resyncs.count == 1)
        #expect(!v.receiveResyncAck(DarkoInputResyncAck(acking: r1), nowUS: t0 + 201_000))
        #expect(!v.isOpen && resumed == 0)
        // A surface after generation 2's lease: the resync on it.
        v.noteSurfacePresented(seq: 3, nowUS: t0 + 210_000)
        let r2 = DarkoInputResync(generation: 2, token: 10, surfacePresentedSeq: 3)
        #expect(resyncs.last == r2 && v.awaitingHostConfirmation == r2)
        #expect(!v.receiveResyncAck(DarkoInputResyncAck(acking: r1), nowUS: t0 + 211_000)) // still r1's: ignored
        #expect(v.receiveResyncAck(DarkoInputResyncAck(acking: r2), nowUS: t0 + 220_000))
        #expect(v.isOpen && resumed == 1)
        // Open, a duplicate ack changes nothing.
        #expect(!v.receiveResyncAck(DarkoInputResyncAck(acking: r2), nowUS: t0 + 221_000) && resumed == 1)

        // An ack that comes after the lease aged out is too late: the wait ended with the pause.
        #expect(v.pollExpiry(nowUS: t0 + 700_000))
        v.receiveLease(lease(2, 20), nowUS: t0 + 1_000_000)
        v.noteSurfacePresented(seq: 4, nowUS: t0 + 1_001_000)
        let r3 = DarkoInputResync(generation: 2, token: 20, surfacePresentedSeq: 4)
        #expect(v.awaitingHostConfirmation == r3)
        #expect(!v.receiveResyncAck(DarkoInputResyncAck(acking: r3), nowUS: t0 + 1_400_000)) // 400 ms after its lease
        #expect(v.isPaused && v.awaitingHostConfirmation == nil && resumed == 1)
        // The next resync, on a fresh lease and surface, is the one that counts; r3's ack still doesn't.
        v.receiveLease(lease(2, 25), nowUS: t0 + 1_500_000)
        v.noteSurfacePresented(seq: 5, nowUS: t0 + 1_501_000)
        let r4 = DarkoInputResync(generation: 2, token: 25, surfacePresentedSeq: 5)
        #expect(resyncs.last == r4 && resyncs.count == 4)
        #expect(!v.receiveResyncAck(DarkoInputResyncAck(acking: r3), nowUS: t0 + 1_502_000))
        // Leases of the same generation keep the wait alive: an ack 600 ms after the resync still opens.
        for i in 1 ... 4 { v.receiveLease(lease(2, 25 + UInt32(i)), nowUS: t0 + 1_500_000 + UInt64(i) * 125_000) }
        #expect(v.receiveResyncAck(DarkoInputResyncAck(acking: r4), nowUS: t0 + 2_100_000))
        #expect(v.isOpen && resumed == 2)
        #expect(v.prepareInput(kind: 2, nowUS: t0 + 2_100_000).stamp?.token == 29) // the newest lease
        // A new connection drops any wait.
        v.reset()
        #expect(v.awaitingHostConfirmation == nil)
    }

    @Test func hostResyncAckAndLeaseEchoRules() throws {
        var gate = HostInputLeaseGate()
        let t0 = ms(0)
        let l1 = gate.issueLease(nowUS: t0)
        #expect(gate.lastViewerEchoUS == nil)
        let r = DarkoInputResync(generation: 1, token: l1.token, surfacePresentedSeq: 7)
        let ok = gate.acceptResync(r, nowUS: t0 + 20_000)
        #expect(ok.ack == DarkoInputResyncAck(generation: 1, echoedToken: l1.token, surfacePresentedSeq: 7))
        #expect(ok.ack?.acks(r) == true && gate.lastViewerEchoUS == t0 + 20_000)
        let l2 = try #require(ok.lease)

        // Lease echoes count only for a token of the current generation within its age limit.
        let fresh = gate.noteLeaseAck(DarkoInputLeaseAck(echoing: l2), nowUS: t0 + 100_000)
        #expect(fresh && gate.lastViewerEchoUS == t0 + 100_000)
        let neverIssued = gate.noteLeaseAck(DarkoInputLeaseAck(generation: 1, token: 999), nowUS: t0 + 110_000)
        let otherGeneration = gate.noteLeaseAck(DarkoInputLeaseAck(generation: 2, token: l2.token),
                                                nowUS: t0 + 110_000)
        let slowRoundTrip = gate.noteLeaseAck(DarkoInputLeaseAck(echoing: l2), nowUS: t0 + 20_000 + 350_001)
        #expect(!neverIssued && !otherGeneration && !slowRoundTrip)
        #expect(gate.lastViewerEchoUS == t0 + 100_000)

        // Nothing held: the watchdog never fires, however long the silence.
        let idle = gate.checkHeldInputDeadline(nowUS: t0 + 60_000_000)
        #expect(idle == nil)

        // A press and a held key, admitted (each a valid stamp: an echo too).
        let l3 = gate.issueLease(nowUS: t0 + 200_000)
        gate.stageStamp(DarkoInputStamp(generation: 1, token: l3.token))
        #expect(gate.evaluateInput(kind: 2, x: 40, y: 50, a: 2, b: 0, nowUS: t0 + 210_000) == .allow)
        gate.stageStamp(DarkoInputStamp(generation: 1, token: l3.token))
        #expect(gate.evaluateInput(kind: 5, x: 53, y: 0, a: 0, b: 0, nowUS: t0 + 220_000) == .allow)
        #expect(gate.lastViewerEchoUS == t0 + 220_000)
        // Exactly the age limit since the last echo is still in touch; a microsecond more is not.
        let atLimit = gate.checkHeldInputDeadline(nowUS: t0 + 220_000 + 350_000)
        #expect(atLimit == nil)
        let pastLimit = gate.checkHeldInputDeadline(nowUS: t0 + 220_000 + 350_001)
        let expiry = try #require(pastLimit)
        #expect(expiry.syntheticReleases == [.buttonUp(button: 0, x: 40, y: 50, clicks: 2), .keyUp(keyCode: 53)])
        #expect(expiry.lease.generation == 2 && gate.generation == 2 && gate.awaitingResync)
        #expect(gate.lastInvalidation == .blackoutExpired && gate.heldButtons.isEmpty && gate.heldKeys.isEmpty)
        let again = gate.checkHeldInputDeadline(nowUS: t0 + 5_000_000)
        #expect(again == nil) // never twice
        // The old generation's echoes no longer count.
        let oldGeneration = gate.noteLeaseAck(DarkoInputLeaseAck(echoing: l3), nowUS: t0 + 600_000)
        #expect(!oldGeneration)
    }

    // MARK: Astra's held-input blackout (INPUT_LEASE_ACK)

    /// Astra, Mac Studio over Tailscale: during a total 3 s blackout the Mac kept a drag's mouse-down for 3.902 s and
    /// Escape for 3.360 s, until the Viewer's own ups got through. Now the Host lets go of both itself once the
    /// Viewer's echoes have been gone for the age limit (500 ms on this 100 ms link), and ignores the late ups.
    @Test @MainActor func astraHeldDragAndEscapeReleasedByHostDuringTotalBlackout() throws {
        let sim = LeaseSim(rttUS: 100_000) // 50 ms each way: a 500 ms age limit
        sim.start()
        #expect(sim.host.maxAgeMs == 500)
        sim.run(toMs: -400)
        sim.send(.down(50, 60)) // the drag starts
        sim.run(toMs: -300)
        sim.send(.keyDown(53)) // Escape held
        sim.run(toMs: -200)
        sim.send(.move(70, 80))
        sim.run(toMs: -100)
        sim.send(.move(90, 100)) // the last pointer the Host accepts
        sim.run(toMs: 0)
        #expect(sim.host.heldButtons == [0] && sim.host.heldKeys == [53])
        #expect(sim.macInputs == [.down(50, 60), .keyDown(53), .move(70, 80), .move(90, 100)])
        let lastEcho = try #require(sim.host.lastViewerEchoUS)
        #expect(lastEcho == ms(-25)) // the lease issued at -125, echoed back

        // Total blackout: not a packet reaches the Host for 3 s (the Viewer's late ups land at 3.5 s).
        sim.blackoutToViewer = ms(0) ..< ms(3000)
        sim.blackoutToHost = ms(0) ..< ms(3450)
        sim.run(toMs: 100)
        sim.send(.move(500, 500)) // still stamped, stuck in the blackout
        sim.run(toMs: 1000)
        // Within the age limit (plus at most a heartbeat) of the last echo: one mouse-up at the last accepted
        // pointer, then Escape up. Not at 3.9 s.
        let firing = try #require(sim.watchdogFirings.first)
        #expect(sim.watchdogFirings.count == 1 && firing.releases == [.up(90, 100), .keyUp(53)])
        #expect(firing.at > lastEcho + 500_000 && firing.at <= lastEcho + 500_000 + 125_000)
        #expect(firing.at == ms(500))
        #expect(sim.host.heldButtons.isEmpty && sim.host.heldKeys.isEmpty && sim.host.generation == 2)
        #expect(sim.host.lastInvalidation == .blackoutExpired && sim.host.awaitingResync)
        #expect(sim.hostDrops.isEmpty) // nothing from the Viewer has arrived

        // The finger lifts and Escape comes up during the blackout: the Viewer sends those ups on its old stamp…
        sim.run(toMs: 1500)
        sim.send(.up(600, 600))
        sim.send(.keyUp(53))
        sim.run(toMs: 3499)
        #expect(sim.hostDrops.isEmpty)
        // …and they land at 3.5 s, refused (an old generation) without a second up.
        sim.run(toMs: 3500)
        #expect(sim.hostDrops.map(\.reason) == [.staleGeneration, .staleGeneration, .staleGeneration])
        #expect(sim.hostDrops.map(\.input) == [.move(500, 500), .up(600, 600), .keyUp(53)])
        let ups = sim.injected.filter { DarkoInputKind.isRelease($0.input.kind) }
        #expect(ups.map(\.input) == [.up(90, 100), .keyUp(53)] && ups.allSatisfy { $0.at == firing.at })
        #expect(sim.watchdogFirings.count == 1)

        // Back to normal: a surface (presented 3558), the resync on generation 2 (at the Host 3608), its ack (3658),
        // and a new drag.
        sim.paint()
        sim.run(toMs: 3657)
        #expect(!sim.viewer.isOpen && sim.resyncsSent.last?.generation == 2)
        sim.run(toMs: 3658)
        #expect(sim.viewer.isOpen && sim.resumedAt.last == ms(3658))
        sim.send(.down(10, 10))
        sim.run(toMs: 3710)
        #expect(sim.host.heldButtons == [0] && sim.macInputs.last == .down(10, 10))
    }

    @Test @MainActor func heldInputOnAStaticDesktopStaysHeldWhileEchoesFlow() {
        let sim = LeaseSim(rttUS: 100_000)
        sim.start()
        sim.run(toMs: 0)
        sim.send(.down(40, 50))
        sim.send(.keyDown(56)) // ⇧ held
        sim.run(toMs: 6000) // six seconds without a picture or an input: only leases and their echoes
        #expect(sim.watchdogFirings.isEmpty && sim.host.heldButtons == [0] && sim.host.heldKeys == [56])
        #expect(sim.host.generation == 1 && sim.pauses.isEmpty && sim.viewer.isOpen)
        #expect(sim.leaseAcksValid >= 45)
        sim.send(.up(40, 50))
        sim.send(.keyUp(56))
        sim.run(toMs: 6100)
        #expect(sim.macInputs == [.down(40, 50), .keyDown(56), .up(40, 50), .keyUp(56)] && sim.hostDrops.isEmpty)

        // The control: the same hold with a Viewer that never echoes leases is let go of after the age limit.
        let silent = LeaseSim(rttUS: 100_000)
        silent.echoLeases = false
        silent.start()
        silent.run(toMs: 0)
        silent.send(.down(40, 50))
        silent.run(toMs: 6000)
        #expect(silent.watchdogFirings.count == 1 && silent.watchdogFirings.first?.releases == [.up(40, 50)])
        #expect((silent.watchdogFirings.first?.at ?? .max) <= ms(50 + 500 + 125))
    }

    // MARK: Astra's slow reopen (the blackout's backlog)

    /// Astra, 5 of 5 outage runs (`stale_resyncs = 1` each): after a blackout the reliable control stream hands the
    /// Viewer its whole backlog of leases at once. The session's static-desktop checkpoint fired on the backlog's
    /// second lease, and the resync went out on that lease's token, issued during the blackout: the Host, measuring
    /// from issue, found it expired, moved to a new generation, and reopening took one more round trip (~200 ms on
    /// the 150 ms-delay runs). Resyncing at the end of the delivery, on its newest token, the first resync is accepted
    /// and the gate reopens one round trip after the link comes back.
    @Test @MainActor func astraBlackoutBacklogResyncsOnItsNewestToken() throws {
        func outage(deferResync: Bool) -> LeaseSim {
            let sim = LeaseSim(deferResync: deferResync)
            sim.checkpointOnSecondLease = true
            sim.start()
            sim.blackoutToViewer = ms(0) ..< ms(3000)
            sim.blackoutToHost = ms(0) ..< ms(3000)
            sim.run(toMs: 3100)
            return sim
        }

        // Before: the resync carried the token issued at 125 ms, 2.9 s old at the Host. A new generation, a second
        // resync, one more round trip.
        let before = outage(deferResync: false)
        let backlogSecond = try #require(before.issued.first { $0.at == ms(125) })
        #expect(before.deliveries.contains { $0.at == ms(3010) && $0.leases == 25 }, "the backlog, all at once")
        #expect(before.resyncsSent.count == 3 && before.resyncsSent[1].token == backlogSecond.lease.token)
        guard case .restarted = before.resyncOutcomes[1] else {
            Issue.record("expected the backlog's resync to restart the generation, got \(before.resyncOutcomes[1])")
            return
        }
        #expect(before.host.generation == 2 && before.resumedAt.last == ms(3050))
        #expect(before.viewer.recovery?.resyncsSent == 2)

        // After: one resync, on the token issued at 3000 ms (20 ms old at the Host), accepted; no new generation.
        let after = outage(deferResync: true)
        let newest = try #require(after.issued.first { $0.at == ms(3000) })
        #expect(after.deliveries.contains { $0.at == ms(3010) && $0.leases == 25 })
        #expect(after.resyncsSent.count == 2 && after.resyncsSent[1].token == newest.lease.token)
        #expect(after.resyncOutcomes.count == 2 && after.resyncOutcomes.allSatisfy(\.isAccepted))
        #expect(after.host.generation == 1 && after.host.lastInvalidation == nil)
        #expect(after.viewer.isOpen && after.resumes == 2 && after.resumedAt.last == ms(3030))
        #expect(after.pauses == [.leaseExpired])

        // The recovery's timings, both sides.
        let recovery = try #require(after.viewer.recovery)
        #expect(recovery.reason == .leaseExpired && recovery.pausedAtUS == ms(236))
        #expect(recovery.firstLeaseAtUS == ms(3010) && recovery.firstSurfaceAtUS == ms(3010))
        #expect(recovery.resyncSentAtUS == ms(3010) && recovery.resyncsSent == 1)
        #expect(recovery.resumedAtUS == ms(3030) && recovery.durationUS == 2_794_000)
        #expect(recovery.leasesReceived == 26, "the backlog and the lease sent with the ack")
        let diagnostics = after.host.diagnostics
        #expect(diagnostics.lastResyncAtUS == ms(3020) && diagnostics.lastResyncTokenAgeUS == 20_000)
        #expect(diagnostics.lastResyncAccepted)
        #expect(diagnostics.lastSilenceStartUS == ms(-105) && diagnostics.lastSilenceEndUS == ms(3020))

        // And the first click after onResumed is admitted once.
        after.tap(300, 400)
        after.run(toMs: 3200)
        #expect(after.macInputs == [.down(300, 400), .up(300, 400)] && after.hostDrops.count == 0)
    }

    /// A resync announced (`onResyncReady`) and not yet sent goes out only if still due: not on an aged-out lease,
    /// not across a generation change without a surface since, and only once.
    @Test @MainActor func deferredResyncIsSentOnceAndOnlyWhileDue() throws {
        let v = ViewerInputLeaseState()
        var ready = 0
        var resyncs: [DarkoInputResync] = []
        v.onResyncReady = { ready += 1 }
        v.onNeedsResync = { resyncs.append($0) }
        let t0 = ms(0)
        #expect(v.sendReadyResync(nowUS: t0) == nil, "nothing announced")

        v.receiveLease(lease(1, 10), nowUS: t0)
        v.noteSurfacePresented(seq: 1, nowUS: t0)
        v.noteSurfacePresented(seq: 2, nowUS: t0)
        #expect(ready == 1 && resyncs.isEmpty && v.awaitingHostConfirmation == nil, "announced once, not sent")
        v.receiveLease(lease(1, 11), nowUS: t0 + 1000)
        let sent = v.sendReadyResync(nowUS: t0 + 1000)
        #expect(sent == DarkoInputResync(generation: 1, token: 11, surfacePresentedSeq: 2) && resyncs == [sent!])
        #expect(v.awaitingHostConfirmation == sent && v.sendReadyResync(nowUS: t0 + 1000) == nil, "only once")

        // A generation change before the flush: no surface since its lease, so nothing goes out.
        let w = ViewerInputLeaseState()
        var wResyncs: [DarkoInputResync] = []
        w.onResyncReady = {}
        w.onNeedsResync = { wResyncs.append($0) }
        w.receiveLease(lease(1, 10), nowUS: t0)
        w.noteSurfacePresented(seq: 1, nowUS: t0)
        w.receiveLease(lease(2, 20), nowUS: t0)
        #expect(w.sendReadyResync(nowUS: t0) == nil && wResyncs.isEmpty)

        // The lease aged out before the flush: nothing goes out. Before the gate has ever opened that is no pause
        // (Wave 10C, `firstLeaseNeverExpiresBeforeTheGateOpens`); once it has, it is "Connection paused".
        let x = ViewerInputLeaseState()
        var xResyncs: [DarkoInputResync] = []
        x.onResyncReady = {}
        x.onNeedsResync = { xResyncs.append($0) }
        x.receiveLease(lease(1, 10), nowUS: t0)
        x.noteSurfacePresented(seq: 1, nowUS: t0)
        #expect(x.sendReadyResync(nowUS: t0 + 351_000) == nil && xResyncs.isEmpty)
        #expect(!x.isPaused && x.status == .closed(.awaitingFirstLease))
        let y = ViewerInputLeaseState()
        var yResyncs: [DarkoInputResync] = []
        y.onNeedsResync = { yResyncs.append($0) }
        y.receiveLease(lease(1, 10), nowUS: t0)
        y.noteSurfacePresented(seq: 1, nowUS: t0)
        #expect(y.receiveResyncAck(DarkoInputResyncAck(acking: try #require(yResyncs.first)), nowUS: t0) && y.isOpen)
        y.onResyncReady = {}
        y.receiveLease(lease(2, 20), nowUS: t0 + 1000)
        y.noteSurfacePresented(seq: 2, nowUS: t0 + 1000)
        #expect(y.sendReadyResync(nowUS: t0 + 352_000) == nil && yResyncs.count == 1 && y.isPaused)
    }

    // MARK: Jitter headroom

    /// Astra's jittery session (8.5 ms RTT, 354 ms age limit): a tap stamped on a lease held ~165 ms, whose trip to
    /// the Host took a 185–220 ms spike, is 354–390 ms old there. Admitted now (within 354 + 250 ms), exactly once.
    /// What the headroom must not let through still isn't: a click stamped at the very edge of the Viewer's window
    /// and held in a blackout (3 s, or only 0.6 s), and a young token of a generation the Host has left.
    @Test @MainActor func jitterSpikesAreAdmittedButBlackoutsAndStaleGenerationsAreNot() throws {
        for spikeMs in [185, 200, 220] as [UInt64] {
            let sim = LeaseSim(rttUS: 8_500, jitterUS: 37_000, deferResync: true)
            sim.start()
            #expect(sim.host.maxAgeMs == 354 && sim.host.admissionLimitMs == 604)
            sim.run(toMs: -1)
            let held = try #require(sim.issued.last { $0.at == ms(-125) })
            sim.extraToViewerUS = 40_000 // the lease issued at 0 is late: at 40 ms the Viewer still holds -125's
            sim.run(toMs: 40)
            sim.extraToViewerUS = 0
            #expect(sim.viewer.isOpen && sim.viewer.lease == held.lease)
            sim.extraToHostUS = spikeMs * 1000
            sim.tap(10, 20)
            sim.extraToHostUS = 0
            sim.run(toMs: 700)
            #expect(sim.macInputs == [.down(10, 20), .up(10, 20)] && sim.hostDrops.isEmpty, "spike \(spikeMs) ms")
            let age = sim.host.diagnostics.lastAdmittedTokenAgeUS
            #expect(age == (165 + spikeMs + 5) * 1000, "issued at -125, stamped at 40, here after 4.25 ms + spike")
            #expect(age > UInt64(sim.host.maxAgeMs) * 1000, "past the age limit alone: refused before the headroom")
            #expect(sim.host.diagnostics.admittedWithinHeadroom == 2 && sim.pauses.isEmpty)
        }

        // A click stamped 5 ms before the Viewer's gate would close, then held in a blackout.
        for blackoutMs in [3000, 600] as [Int64] {
            let sim = LeaseSim(rttUS: 8_500, jitterUS: 37_000, deferResync: true)
            sim.start()
            sim.blackoutToViewer = ms(0) ..< ms(blackoutMs)
            sim.blackoutToHost = ms(0) ..< ms(blackoutMs)
            sim.run(toMs: 229) // the -125 lease arrived at -120: 349 ms old by receipt
            #expect(sim.viewer.isOpen)
            sim.tap(10, 20)
            sim.run(toMs: 235)
            #expect(sim.viewer.isPaused)
            sim.run(toMs: blackoutMs + 100)
            #expect(sim.macInputs.isEmpty, "blackout \(blackoutMs) ms")
            #expect(sim.hostDrops.map(\.reason) == [.expired, .expired])
        }

        // A young token of a generation the Host has left.
        let sim = LeaseSim(rttUS: 8_500, jitterUS: 37_000, deferResync: true)
        sim.start()
        sim.run(toMs: 10)
        #expect(sim.invalidate(.displaySwitch).isEmpty)
        sim.tap(10, 20) // the Viewer hasn't seen generation 2's lease yet: stamped with a 10 ms-old token
        sim.run(toMs: 15)
        #expect(sim.macInputs.isEmpty && sim.hostDrops.map(\.reason) == [.staleGeneration, .staleGeneration])
    }

    /// The headroom leaves silence alone: with a button held, a total blackout still has the Host let go of it at
    /// the first heartbeat past the 354 ms age limit since the Viewer's last word (375 ms after the cut), not past
    /// the 604 ms admission limit.
    @Test @MainActor func heldInputWatchdogStillUsesTheAgeLimit() throws {
        let sim = LeaseSim(rttUS: 8_500, jitterUS: 37_000, deferResync: true)
        sim.start()
        sim.run(toMs: -50)
        sim.send(.down(40, 50)) // reaches the Host at -45: its last word before the cut
        sim.run(toMs: -1)
        #expect(sim.host.heldButtons == [0] && sim.macInputs == [.down(40, 50)])
        sim.blackoutToViewer = ms(0) ..< ms(3000)
        sim.blackoutToHost = ms(0) ..< ms(3000)
        sim.run(toMs: 3000)
        let firing = try #require(sim.watchdogFirings.first)
        #expect(sim.watchdogFirings.count == 1 && firing.releases == [.up(40, 50)])
        #expect(firing.at == ms(375) && firing.at <= ms(500))
        #expect(sim.host.heldButtons.isEmpty && sim.host.generation == 2)
    }

    // MARK: Wi-Fi stall tolerance

    /// Recurring 450 ms and 1.5 s Wi-Fi stalls adapt `maxAgeMs` in a decaying 60–120 s window so subsequent stalls
    /// ride through with zero "Connection paused" flashes, then decay back to 350 ms once the path stays quiet.
    @Test @MainActor func wifiStallsAdaptMaxAgeAndPreventRepeatedPauses() throws {
        let sim = LeaseSim(rttUS: 8_000, jitterUS: 10_000, deferResync: true)
        sim.start()
        #expect(sim.host.maxAgeMs == 350 && sim.host.observedStallMs == 0)

        // First 450 ms bidirectional Wi-Fi stall: Viewer pauses once, Host learns the stall on recovery.
        sim.blackoutToViewer = ms(0) ..< ms(450)
        sim.blackoutToHost = ms(0) ..< ms(450)
        sim.run(toMs: 460)
        sim.paint()
        sim.run(toMs: 700)
        #expect(sim.viewer.isOpen)
        #expect(sim.pauses.count == 1)
        #expect(sim.host.observedStallMs >= 450 && sim.host.maxAgeMs >= 675 && sim.host.maxAgeMs <= 800,
                "observed=\(sim.host.observedStallMs) maxAge=\(sim.host.maxAgeMs)")

        // Follow-up 450 ms stalls 5 s and 30 s later: zero new pauses, taps admitted cleanly.
        for startMs in [5_000, 30_000] as [Int64] {
            sim.run(toMs: startMs - 1)
            sim.blackoutToViewer = ms(startMs) ..< ms(startMs + 450)
            sim.blackoutToHost = ms(startMs) ..< ms(startMs + 450)
            sim.run(toMs: startMs + 700)
            #expect(sim.viewer.isOpen, "stall at \(startMs) ms must not pause")
            #expect(sim.pauses.count == 1, "unexpected extra pause at \(startMs) ms")
        }

        // Larger 1450 ms Wi-Fi stall adapts up to stallMaxAgeCeilingMs (1650 ms), so a follow-up 1350 ms stall
        // rides through without pausing.
        sim.run(toMs: 40_000 - 1)
        sim.blackoutToViewer = ms(40_000) ..< ms(41_450)
        sim.blackoutToHost = ms(40_000) ..< ms(41_450)
        sim.run(toMs: 41_500)
        sim.paint()
        sim.run(toMs: 42_000)
        #expect(sim.viewer.isOpen)
        #expect(sim.host.maxAgeMs == HostInputLeaseGate.stallMaxAgeCeilingMs, "maxAge=\(sim.host.maxAgeMs)")
        #expect(sim.host.heldInputMaxAgeMs == 800, "held-input cap stays bounded at 800 ms")
        let pausesBefore = sim.pauses.count
        sim.run(toMs: 50_000 - 1)
        sim.blackoutToViewer = ms(50_000) ..< ms(51_350)
        sim.blackoutToHost = ms(50_000) ..< ms(51_350)
        sim.run(toMs: 52_000)
        #expect(sim.viewer.isOpen && sim.pauses.count == pausesBefore, "follow-up 1.35 s stall must not pause")

        // After two quiet stall windows (125 s), tolerance decays back to the clean-link 350 ms baseline.
        sim.run(toMs: 180_000)
        #expect(sim.host.observedStallMs == 0 && sim.host.maxAgeMs == 350,
                "did not decay: observed=\(sim.host.observedStallMs) maxAge=\(sim.host.maxAgeMs)")
    }

    /// A 3-second blackout never teaches stall memory, always pauses the Viewer, refuses clicks held across it, and
    /// releases held buttons/keys within the 800 ms base ceiling even when stall tolerance is at 1650 ms.
    @Test @MainActor func threeSecondBlackoutNeverLoosensLeaseAndKeepsHeldInputWatchdogTight() throws {
        // 1. Clean link + 3 s blackout: blackout is ignored (> stallMaxUS).
        let clean = LeaseSim(rttUS: 8_000, jitterUS: 10_000, deferResync: true)
        clean.start()
        clean.blackoutToViewer = ms(0) ..< ms(3000)
        clean.blackoutToHost = ms(0) ..< ms(3000)
        clean.run(toMs: 3010)
        clean.paint()
        clean.run(toMs: 3500)
        #expect(clean.viewer.isOpen)
        #expect(clean.host.observedStallMs == 0 && clean.host.maxAgeMs == 350,
                "3 s blackout loosened lease: observed=\(clean.host.observedStallMs) maxAge=\(clean.host.maxAgeMs)")

        // 2. Link with 1650 ms stall tolerance + held button + 3 s blackout: watchdog still fires at ≤ 800 ms + 125 ms,
        //    Viewer pauses, and a click stamped right before the blackout is still refused as expired.
        let adapted = LeaseSim(rttUS: 8_000, jitterUS: 10_000, deferResync: true)
        adapted.start()
        adapted.host.notePathStall(durationUS: 1_500_000, nowUS: adapted.nowUS)
        adapted.run(toMs: 500)
        #expect(adapted.host.maxAgeMs == HostInputLeaseGate.stallMaxAgeCeilingMs)
        #expect(adapted.host.heldInputMaxAgeMs == 800)

        adapted.send(.down(40, 50))
        adapted.run(toMs: 550)
        #expect(adapted.host.heldButtons == [0])

        adapted.blackoutToViewer = ms(600) ..< ms(3600)
        adapted.blackoutToHost = ms(600) ..< ms(3600)
        adapted.run(toMs: 700)
        adapted.tap(10, 20) // stamped during blackout on the 1650 ms lease, held until t = 3600 (age ~3000 ms > 1900 ms)
        adapted.run(toMs: 2500)
        #expect(adapted.viewer.isPaused, "Viewer must pause during a 3 s blackout even at 1650 ms stall tolerance")
        let firing = try #require(adapted.watchdogFirings.first)
        #expect(firing.releases == [.up(40, 50)])
        #expect(firing.at <= ms(600 + 800 + 125),
                "held button must release within 800 ms ceiling + 1 heartbeat, fired at \(firing.at / 1000) ms")

        adapted.run(toMs: 4200)
        #expect(!adapted.macInputs.contains(.down(10, 20)), "click held across 3 s blackout must be refused")
    }
}
