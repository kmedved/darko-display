import DarkoCore
import Testing

/// 0x90–0x94, checked with every other message's by `DarkoWireTests`: exact bytes both ways, every shorter body
/// malformed, extra bytes ignored, and the fuzz.
extension WireVectors {
    static let remoteMicGolden: [(DarkoExtMessage, [UInt8])] = [
        (.remoteMicCaps(DarkoRemoteMicCaps(flags: [.driverInstalled, .listeningNow, .canUse], mode: .ask)),
         [0x90, 0x0B, 0x01, 0x01, 0, 0, 0, 0, 0]),
        (.remoteMicCaps(DarkoRemoteMicCaps(flags: [.driverInstalled, .active, .canUse], mode: .always,
                                           activeSessionID: 0x0102_0304)),
         [0x90, 0x0D, 0x02, 0x01, 0x04, 0x03, 0x02, 0x01, 0]),
        (.remoteMicCaps(DarkoRemoteMicCaps(flags: [], mode: .off, reason: "Off on this Mac")),
         [0x90, 0x00, 0x00, 0x01, 0, 0, 0, 0] + str8("Off on this Mac")),
        (.remoteMicStart(DarkoRemoteMicStart(seq: 0x0102, sessionID: 0x0304_0506, leaseTTLMs: 600,
                                             leaseGeneration: 0x0A0B, leaseToken: 0x1122_3344,
                                             cookie: [0xF8, 0xE6, 0x20])!),
         [0x91, 0x02, 0x01, 0x06, 0x05, 0x04, 0x03, 0x01, 0xE0, 0x01, 0x58, 0x02,
          0x0B, 0x0A, 0, 0, 0x44, 0x33, 0x22, 0x11, 0x03, 0xF8, 0xE6, 0x20]),
        (.remoteMicStart(DarkoRemoteMicStart(seq: 1, sessionID: 2, codec: 9, framesPerPacket: 512, leaseTTLMs: 1000,
                                             cookie: [])!),
         [0x91, 1, 0, 2, 0, 0, 0, 9, 0x00, 0x02, 0xE8, 0x03, 0, 0, 0, 0, 0, 0, 0, 0, 0]),
        (.remoteMicState(DarkoRemoteMicState(seq: 0x0102, sessionID: 0x0304_0506, status: .active,
                                             leaseGrantedMs: 600)),
         [0x92, 0x02, 0x01, 0x06, 0x05, 0x04, 0x03, 0x01, 0x58, 0x02, 0]),
        (.remoteMicState(DarkoRemoteMicState(seq: 1, sessionID: 2, status: .busyOtherMic, note: "Yeti")),
         [0x92, 1, 0, 2, 0, 0, 0, 6, 0, 0] + str8("Yeti")),
        (.remoteMicAudio(DarkoRemoteMicAudio(sessionID: 0x0102_0304, seq: 0x0506_0708, packets: [[0xAA], [0xBB, 0xCC]],
                                             leaseGeneration: 0x0A0B, leaseToken: 0x1122_3344)!),
         [0x93, 0x04, 0x03, 0x02, 0x01, 0x08, 0x07, 0x06, 0x05, 0x0B, 0x0A, 0, 0, 0x44, 0x33, 0x22, 0x11, 2,
          1, 0, 0xAA, 2, 0, 0xBB, 0xCC]),
        (.remoteMicStop(DarkoRemoteMicStop(sessionID: 0x0102_0304, reason: .user)), [0x94, 0x04, 0x03, 0x02, 0x01, 0]),
        (.remoteMicStop(DarkoRemoteMicStop(sessionID: 1, reason: .disconnect)), [0x94, 1, 0, 0, 0, 6]),
    ]

    private static let audioHeader: [UInt8] = [0x93, 1, 0, 0, 0] + bytes(0, 12)

    static let remoteMicEdges: [[UInt8]] = [
        [0x90, 0, 0, 1, 0, 0, 0, 0, 128] + bytes(0x61, 128),
        [0x91, 1, 0, 1, 0, 0, 0, 1, 0xE0, 1, 0x58, 2, 0, 0, 0, 0, 0, 0, 0, 0, 128] + bytes(0x61, 128),
        [0x92, 1, 0, 1, 0, 0, 0, 8, 0, 0, 128] + bytes(0x61, 128),
        audioHeader + [1, 0x00, 0x02] + bytes(0x61, 512),
        audioHeader + [8] + (0 ..< 8).flatMap { _ in [1, 0, 0x61] as [UInt8] },
    ]

    static let remoteMicMalformed: [[UInt8]] = [
        [0x90, 0, 3, 1, 0, 0, 0, 0, 0], // mode 3
        [0x90, 0, 0, 1, 0, 0, 0, 0, 129] + bytes(0x61, 129), // reason over 128 bytes
        [0x90, 0, 0, 1, 0, 0, 0, 0, 1, 0xFF], // not UTF-8
        [0x91, 1, 0, 1, 0, 0, 0, 1, 0xE0, 1, 0x58, 2, 0, 0, 0, 0, 0, 0, 0, 0, 129] + bytes(0x61, 129), // cookie over 128 bytes
        [0x91, 1, 0, 1, 0, 0, 0, 1, 0xE0, 1, 0x58, 2, 0, 0, 0, 0, 0, 0, 0, 0, 3, 1, 2], // cookie cut short
        [0x92, 1, 0, 1, 0, 0, 0, 9, 0, 0, 0], // status 9
        [0x92, 1, 0, 1, 0, 0, 0, 0, 0, 0, 129] + bytes(0x61, 129), // note over 128 bytes
        audioHeader + [0], // no packet
        audioHeader + [9] + (0 ..< 9).flatMap { _ in [1, 0, 0x61] as [UInt8] }, // nine packets
        audioHeader + [1, 0, 0], // an empty packet
        audioHeader + [1, 0x01, 0x02] + bytes(0x61, 513), // a packet over 512 bytes
        audioHeader + [2, 1, 0, 0x61], // two promised, one there
        [0x94, 1, 0, 0, 0, 7], // reason 7
    ]
}

@Suite("The iPhone as the Mac's microphone: on the wire")
struct RemoteMicWireTests {
    @Test func rawValuesAndBounds() {
        #expect(DarkoFeatures.all.contains(.remoteMic) && DarkoFeatures.remoteMic.rawValue == 1 << 12)
        #expect(DarkoRemoteMicMode.allCases.map(\.rawValue) == Array(0 ... 2))
        #expect(DarkoRemoteMicStatus.allCases.map(\.rawValue) == Array(0 ... 8))
        #expect(DarkoRemoteMicStopReason.allCases.map(\.rawValue) == Array(0 ... 6))
        #expect([DarkoRemoteMicFlags.driverInstalled, .listeningNow, .active, .canUse].map(\.rawValue)
                == (0 ... 3).map { 1 << $0 })
        #expect([DarkoRemoteMicCaps.sub, DarkoRemoteMicStart.sub, DarkoRemoteMicState.sub, DarkoRemoteMicAudio.sub,
                 DarkoRemoteMicStop.sub] == Array(0x90 ... 0x94))
        #expect(DarkoRemoteMicStart(seq: 1, sessionID: 1, cookie: bytes(1, 129)) == nil)
        #expect(DarkoRemoteMicCaps(flags: [], mode: .ask, reason: String(repeating: "é", count: 99)).reason.utf8.count
                == 128)
        for packets in [[], [[]], Array(repeating: [1], count: 9), [bytes(1, 513)]] as [[[UInt8]]] {
            #expect(DarkoRemoteMicAudio(sessionID: 1, seq: 0, packets: packets) == nil)
        }
    }
}

@Suite("The iPhone as the Mac's microphone: consent, and what ends it")
struct RemoteMicPolicyTests {
    private static func caps(_ flags: DarkoRemoteMicFlags = [.driverInstalled, .canUse],
                             mode: DarkoRemoteMicMode = .ask) -> DarkoRemoteMicCaps {
        DarkoRemoteMicCaps(flags: flags, mode: mode)
    }

    /// Everything as a start needs it.
    private static func ready(_ caps: DarkoRemoteMicCaps = caps()) -> RemoteMicConditions {
        RemoteMicConditions(connected: true, negotiated: true, caps: caps, foreground: true, unlocked: true)
    }

    private static let listening = caps([.driverInstalled, .canUse, .listeningNow])
    private static let always = caps([.driverInstalled, .canUse, .listeningNow], mode: .always)

    @Test func startsOnlyWhenEveryConditionHolds() {
        #expect(RemoteMicPolicy.refusal(Self.ready()) == nil)
        let without: [(RemoteMicRefusal, (inout RemoteMicConditions) -> Void)] = [
            (.notConnected, { $0.connected = false }), (.notOffered, { $0.negotiated = false }),
            (.notOffered, { $0.caps = nil }), (.background, { $0.foreground = false }),
            (.appLocked, { $0.unlocked = false }), (.macLocked, { $0.macLocked = true }),
            (.dictating, { $0.dictating = true }),
            (.offOnHost, { $0.caps = Self.caps([.driverInstalled], mode: .off) }),
            (.driverMissing, { $0.caps = Self.caps([.canUse]) }),
            (.notAllowed, { $0.caps = Self.caps([.driverInstalled]) }),
        ]
        #expect(Set(without.map { "\($0.0)" }).count == RemoteMicRefusal.allCases.count)
        for (refusal, change) in without {
            var conditions = Self.ready(), policy = RemoteMicPolicy()
            change(&conditions)
            let refused = policy.start(sessionID: 1, conditions)
            #expect(refused == refusal && !policy.isOn)
        }
    }

    /// Every event ends a session, tells the Host why unless the Host ended it, and nothing but the person's own start
    /// brings one back: not the caps coming again, nor a Mac that may start it by itself.
    @Test func everyEventEndsItForGood() {
        // (`demotedToViewOnly` and `hostEnded` are the Host's own.)
        let told: [RemoteMicPolicy.Event: DarkoRemoteMicStopReason] = [
            .stopTapped: .user, .leftForeground: .background, .appLocked: .locked, .macLocked: .locked,
            .disconnected: .disconnect, .audioInterrupted: .interruption, .audioRouteChanged: .routeChange,
            .dictationStarted: .dictation,
        ]
        for event in RemoteMicPolicy.Event.allCases {
            var policy = RemoteMicPolicy()
            let nothingOn = policy.end(event)
            policy.capsArrived(Self.always)
            let refusal = policy.start(sessionID: 7, Self.ready(Self.always))
            let stop = policy.end(event), again = policy.end(event)
            #expect(nothingOn == nil && refusal == nil && again == nil && !policy.isOn, "once")
            #expect(stop?.sessionID == 7 && stop?.tell == told[event], "\(event)")
            policy.capsArrived(Self.always)
            let restarted = policy.startForMac(sessionID: 8, allowedHere: true, Self.ready(Self.always))
            #expect(!restarted, "\(event)")
            // Another app on the Mac starts to listen: only after the person's own stop may the Mac start it again.
            policy.capsArrived(Self.caps(mode: .always))
            policy.capsArrived(Self.always)
            let later = policy.startForMac(sessionID: 9, allowedHere: true, Self.ready(Self.always))
            #expect(later == (event == .stopTapped), "\(event)")
            _ = policy.end(.stopTapped)
            let byHand = policy.start(sessionID: 10, Self.ready(Self.always))
            #expect(byHand == nil && !policy.cutShort, "\(event)")
        }
    }

    @Test func asksWhileTheMacListens() {
        var policy = RemoteMicPolicy()
        policy.capsArrived(Self.caps())
        #expect(!policy.asks(Self.ready()), "nobody listens")
        policy.capsArrived(Self.listening)
        #expect(policy.asks(Self.ready(Self.listening)))
        var away = Self.ready(Self.listening)
        away.dictating = true
        #expect(!policy.asks(away), "a tap couldn't start it")
        #expect(!policy.asks(Self.ready(Self.caps([.driverInstalled, .listeningNow]))), "View Only")
        // Waved away: not again for this one, but for the next.
        policy.dismissed()
        policy.capsArrived(Self.listening)
        #expect(!policy.asks(Self.ready(Self.listening)))
        policy.capsArrived(Self.caps())
        policy.capsArrived(Self.listening)
        #expect(policy.asks(Self.ready(Self.listening)))
        // Used, then stopped by hand: answered. Cut short: a tap away.
        _ = policy.start(sessionID: 1, Self.ready(Self.listening))
        #expect(policy.isOn && !policy.asks(Self.ready(Self.listening)))
        _ = policy.end(.stopTapped)
        #expect(!policy.asks(Self.ready(Self.listening)))
        _ = policy.start(sessionID: 2, Self.ready(Self.listening))
        _ = policy.end(.audioInterrupted)
        #expect(policy.asks(Self.ready(Self.listening)))
    }

    @Test func theMacStartsItOnlyWithBothSettingsOn() {
        func starts(_ caps: DarkoRemoteMicCaps, allowedHere: Bool, _ change: (inout RemoteMicConditions) -> Void = { _ in })
            -> Bool {
            var policy = RemoteMicPolicy(), conditions = Self.ready(caps)
            change(&conditions)
            policy.capsArrived(caps)
            return policy.startForMac(sessionID: 1, allowedHere: allowedHere, conditions) && policy.sessionID == 1
        }
        #expect(starts(Self.always, allowedHere: true))
        #expect(!starts(Self.always, allowedHere: false), "off here, the default")
        #expect(!starts(Self.listening, allowedHere: true), "Ask on the Mac")
        #expect(!starts(Self.caps(mode: .always), allowedHere: true), "nobody listens")
        #expect(!starts(Self.always, allowedHere: true) { $0.foreground = false })
        #expect(!starts(Self.always, allowedHere: true) { $0.unlocked = false })
        #expect(!starts(Self.always, allowedHere: true) { $0.dictating = true })
    }
}
