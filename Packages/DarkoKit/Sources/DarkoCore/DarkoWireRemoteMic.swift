// `DARKO_EXT` sub-ops for the iPhone as the Mac's microphone (`DarkoFeatures.remoteMic`, 0x90–0x94): what the Host offers
// and whether an app there is listening, a session's start and its state, its sound, and its stop. The sound goes the
// other way from everything on the darko stream, so it rides the control stream: about 10 kB/s with its framing. `str8`
// is a u8 length plus UTF-8.
//
// A session is for a person who may control the Mac, and ends for good: nothing on either side starts it again by itself
// (`RemoteMicPolicy`).

/// What the Host's owner allows.
public enum DarkoRemoteMicMode: UInt8, Sendable, CaseIterable, DarkoWireField {
    case off = 0
    /// The person at the Viewer starts it.
    case ask = 1
    /// The Mac may start it, on a Viewer whose own setting allows that too.
    case always = 2
}

// MARK: - 0x90 REMOTE_MIC_CAPS

/// `REMOTE_MIC_CAPS.flags`. Unknown bits are ignored on decode.
public struct DarkoRemoteMicFlags: OptionSet, Sendable, Hashable, DarkoWireField {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    /// The Mac has the virtual microphone.
    public static let driverInstalled = DarkoRemoteMicFlags(rawValue: 1 << 0)
    /// An app on the Mac records from it now.
    public static let listeningNow = DarkoRemoteMicFlags(rawValue: 1 << 1)
    /// A session of this Viewer's is on (`activeSessionID`).
    public static let active = DarkoRemoteMicFlags(rawValue: 1 << 2)
    /// This peer may start one now: a person, not View Only, the Mac unlocked, the Host's mode not off.
    public static let canUse = DarkoRemoteMicFlags(rawValue: 1 << 3)
    public static let known: DarkoRemoteMicFlags = [.driverInstalled, .listeningNow, .active, .canUse]
}

/// `0x90 REMOTE_MIC_CAPS` (Host → Viewer): `flags u8 · mode u8 · codec u8 · activeSessionID u32 · reason str8 (≤128 B)`,
/// after `EXT_HELLO` and whenever it changes. `reason`: why it can't be used, or empty.
public struct DarkoRemoteMicCaps: DarkoWirePayload, Equatable, Sendable {
    public static let sub: UInt8 = 0x90
    public static let maxReasonBytes = 128

    public var flags: DarkoRemoteMicFlags
    public var mode: DarkoRemoteMicMode
    /// `DarkoRemoteMicStart.codec`'s value this Host takes.
    public var codec: UInt8
    public var activeSessionID: UInt32
    public private(set) var reason: String

    /// `reason` is cut to its cap at a character boundary.
    public init(flags: DarkoRemoteMicFlags, mode: DarkoRemoteMicMode, codec: UInt8 = DarkoRemoteMicStart.aacELDMono48k,
                activeSessionID: UInt32 = 0, reason: String = "") {
        self.flags = flags.intersection(.known)
        self.mode = mode
        self.codec = codec
        self.activeSessionID = activeSessionID
        self.reason = DarkoUTF8.truncated(reason, maxBytes: Self.maxReasonBytes)
    }

    public var driverInstalled: Bool { flags.contains(.driverInstalled) }
    public var listeningNow: Bool { flags.contains(.listeningNow) }
    public var active: Bool { flags.contains(.active) }
    public var canUse: Bool { flags.contains(.canUse) }

    init(wire r: inout DarkoByteReader) throws {
        try self.init(flags: r(), mode: r(), codec: r(), activeSessionID: r(),
                      reason: r.string(maxBytes: Self.maxReasonBytes))
    }

    func put(into w: inout DarkoByteWriter) {
        w(flags, mode, codec, activeSessionID)
        w.string(reason)
    }
}

// MARK: - 0x91 REMOTE_MIC_START

/// `0x91 REMOTE_MIC_START` (Viewer → Host): `seq u16 · sessionID u32 · codec u8 · framesPerPacket u16 · leaseTTLMs u16 ·
/// leaseGeneration u32 · leaseToken u32 · cookieLen u8 (≤128) · cookie`. The Viewer picks `sessionID` (not 0) and is
/// already recording; a `REMOTE_MIC_STATE` with this `seq` answers. `leaseTTLMs`: how long the Host may go without its
/// sound before it ends the session, which it keeps within `leaseRange`. The stamp is the input lease's
/// (`DarkoHumanTextSend`'s rule): a start from before a blackout never switches the Mac's microphone after it.
public struct DarkoRemoteMicStart: DarkoWirePayload, Equatable, Sendable {
    public static let sub: UInt8 = 0x91
    public static let maxCookieBytes = 128
    /// AAC-ELD, 48 kHz mono.
    public static let aacELDMono48k: UInt8 = 1
    public static let leaseRange: ClosedRange<UInt16> = 300 ... 2000
    /// Past the 0.4–1.6 s a Wi-Fi link stalls for now and then (`HostInputLeaseGate.stallMaxUS`): a session ended by one
    /// wouldn't come back by itself. (The driver goes silent sooner: `RemoteMicFeeder.leaseMS`.)
    public static let defaultLeaseMs: UInt16 = 2000

    public var seq: UInt16
    public var sessionID: UInt32
    public var codec: UInt8
    public var framesPerPacket: UInt16
    public var leaseTTLMs: UInt16
    public var leaseGeneration: UInt32
    public var leaseToken: UInt32
    public private(set) var cookie: [UInt8]

    /// Nil for a cookie over its cap.
    public init?(seq: UInt16, sessionID: UInt32, codec: UInt8 = Self.aacELDMono48k, framesPerPacket: UInt16 = 480,
                 leaseTTLMs: UInt16 = Self.defaultLeaseMs, leaseGeneration: UInt32 = 0, leaseToken: UInt32 = 0,
                 cookie: some Collection<UInt8>) {
        guard cookie.count <= Self.maxCookieBytes else { return nil }
        self.seq = seq
        self.sessionID = sessionID
        self.codec = codec
        self.framesPerPacket = framesPerPacket
        self.leaseTTLMs = leaseTTLMs
        self.leaseGeneration = leaseGeneration
        self.leaseToken = leaseToken
        self.cookie = Array(cookie)
    }

    init(wire r: inout DarkoByteReader) throws {
        let seq: UInt16 = try r(), sessionID: UInt32 = try r(), codec: UInt8 = try r()
        let frames: UInt16 = try r(), lease: UInt16 = try r()
        let generation: UInt32 = try r(), token: UInt32 = try r()
        let count = try r(in: 0 ... UInt8(Self.maxCookieBytes))
        self = try Self(seq: seq, sessionID: sessionID, codec: codec, framesPerPacket: frames, leaseTTLMs: lease,
                        leaseGeneration: generation, leaseToken: token, cookie: r.take(Int(count))).orMalformed()
    }

    func put(into w: inout DarkoByteWriter) {
        w(seq, sessionID, codec, framesPerPacket, leaseTTLMs, leaseGeneration, leaseToken, UInt8(cookie.count))
        w.bytes(cookie)
    }
}

// MARK: - 0x92 REMOTE_MIC_STATE

/// `REMOTE_MIC_STATE.status`. Anything but `active`: no session is on, and it doesn't come back by itself.
public enum DarkoRemoteMicStatus: UInt8, Sendable, CaseIterable, DarkoWireField {
    case off = 0
    case active = 1
    /// The Mac doesn't have the virtual microphone.
    case driverMissing = 2
    /// The Host's owner turned it off, or the Host doesn't offer it.
    case disabledOnHost = 3
    /// A view-only key or an agent.
    case notAllowed = 4
    case locked = 5
    /// An app on the Mac is recording from another microphone.
    case busyOtherMic = 6
    /// The sound stopped coming.
    case leaseExpired = 7
    case failed = 8
}

/// `0x92 REMOTE_MIC_STATE` (Host → Viewer): `seq u16 · sessionID u32 · status u8 · leaseGrantedMs u16 · note str8
/// (≤128 B)`: a start's answer, and the end of a session whoever ended it. `seq` is its start's.
public struct DarkoRemoteMicState: DarkoWirePayload, Equatable, Sendable {
    public static let sub: UInt8 = 0x92
    public static let maxNoteBytes = 128

    public var seq: UInt16
    public var sessionID: UInt32
    public var status: DarkoRemoteMicStatus
    public var leaseGrantedMs: UInt16
    /// What to add to `status` for the person (the other microphone's name), or empty.
    public private(set) var note: String

    /// `note` is cut to its cap at a character boundary.
    public init(seq: UInt16, sessionID: UInt32, status: DarkoRemoteMicStatus, leaseGrantedMs: UInt16 = 0,
                note: String = "") {
        self.seq = seq
        self.sessionID = sessionID
        self.status = status
        self.leaseGrantedMs = leaseGrantedMs
        self.note = DarkoUTF8.truncated(note, maxBytes: Self.maxNoteBytes)
    }

    init(wire r: inout DarkoByteReader) throws {
        try self.init(seq: r(), sessionID: r(), status: r(), leaseGrantedMs: r(),
                      note: r.string(maxBytes: Self.maxNoteBytes))
    }

    func put(into w: inout DarkoByteWriter) {
        w(seq, sessionID, status, leaseGrantedMs)
        w.string(note)
    }
}

// MARK: - 0x93 REMOTE_MIC_AUDIO

/// `0x93 REMOTE_MIC_AUDIO` (Viewer → Host): `sessionID u32 · seq u32 · leaseGeneration u32 · leaseToken u32 ·
/// packetCount u8 (1…8) · [len u16 (1…512) · bytes] × n`. `seq` numbers the first packet. The stamp is the input lease's
/// (`DarkoMenuBarInvoke`'s rule): what was said before a blackout is never heard after it.
public struct DarkoRemoteMicAudio: DarkoWirePayload, Equatable, Sendable {
    public static let sub: UInt8 = 0x93
    public static let maxPackets = 8
    public static let maxPacketBytes = 512

    public var sessionID: UInt32
    public var seq: UInt32
    public var leaseGeneration: UInt32
    public var leaseToken: UInt32
    public private(set) var packets: [[UInt8]]

    /// Nil for no packet or more than 8, or one that is empty or over 512 bytes.
    public init?(sessionID: UInt32, seq: UInt32, packets: [[UInt8]], leaseGeneration: UInt32 = 0,
                 leaseToken: UInt32 = 0) {
        guard (1 ... Self.maxPackets).contains(packets.count),
              packets.allSatisfy({ (1 ... Self.maxPacketBytes).contains($0.count) }) else { return nil }
        self.sessionID = sessionID
        self.seq = seq
        self.packets = packets
        self.leaseGeneration = leaseGeneration
        self.leaseToken = leaseToken
    }

    init(wire r: inout DarkoByteReader) throws {
        let sessionID: UInt32 = try r(), seq: UInt32 = try r(), generation: UInt32 = try r(), token: UInt32 = try r()
        let count = try r(in: 1 ... UInt8(Self.maxPackets))
        let packets = try (0 ..< count).map { _ in
            Array(try r.take(Int(try r(in: 1 ... UInt16(Self.maxPacketBytes)))))
        }
        self = try Self(sessionID: sessionID, seq: seq, packets: packets, leaseGeneration: generation,
                        leaseToken: token).orMalformed()
    }

    func put(into w: inout DarkoByteWriter) {
        w(sessionID, seq, leaseGeneration, leaseToken, UInt8(packets.count))
        for packet in packets {
            w(UInt16(packet.count))
            w.bytes(packet)
        }
    }
}

// MARK: - 0x94 REMOTE_MIC_STOP

/// Why the Viewer stopped (`RemoteMicPolicy`).
public enum DarkoRemoteMicStopReason: UInt8, Sendable, CaseIterable, DarkoWireField {
    /// The person tapped Stop.
    case user = 0
    /// The app left the front.
    case background = 1
    /// The app lock, or the Mac's lock screen.
    case locked = 2
    /// A call, Siri or another app took the microphone.
    case interruption = 3
    /// Headphones came or went.
    case routeChange = 4
    /// Dictation on this device started.
    case dictation = 5
    /// The connection to the Mac is ending.
    case disconnect = 6
}

/// `0x94 REMOTE_MIC_STOP` (Viewer → Host): `sessionID u32 · reason u8`. A `REMOTE_MIC_STATE` (`off`) answers.
public struct DarkoRemoteMicStop: DarkoWirePayload, Equatable, Sendable {
    public static let sub: UInt8 = 0x94
    public var sessionID: UInt32
    public var reason: DarkoRemoteMicStopReason

    public init(sessionID: UInt32, reason: DarkoRemoteMicStopReason) {
        self.sessionID = sessionID
        self.reason = reason
    }

    init(wire r: inout DarkoByteReader) throws { try self.init(sessionID: r(), reason: r()) }
    func put(into w: inout DarkoByteWriter) { w(sessionID, reason) }
}
