// darko-display's Host-issued input freshness lease (`DarkoFeatures.inputLease`, sub-ops 0x50–0x54). A Viewer-side
// stall gate alone cannot stop a tap sent 1 ms before the gate closes: it is already queued on QUIC's reliable
// control stream and reaches the Host seconds later, after the link recovers. So the Host hands out short-lived
// tokens (`INPUT_LEASE`, every heartbeat, unchanged desktops included), the Viewer stamps every INPUT with the one it
// holds at recognition time (`INPUT_STAMP`), and the Host refuses any INPUT whose token is older than the lease's age
// limit, measured on the Host's own clock from when it issued the token (no clock sync). Peers without the bit keep
// plain INPUT and the Viewer's best-effort stall gate.
//
// Two echoes close the races. The Viewer reopens only on the Host's `INPUT_RESYNC_ACK` for the very resync it sent, so
// a resync whose token aged out in flight never lets a click through ahead of the Host's new generation. And the Viewer
// echoes every lease (`INPUT_LEASE_ACK`), so a Host still holding a button or key this session pressed lets go of it
// itself once nothing fresh has come back for the age limit, instead of waiting out a blackout for the Viewer's own up.
//
// The state machines that use them are in `InputLease.swift`.

// MARK: - 0x50 INPUT_LEASE

/// `0x50 INPUT_LEASE` (Host → Viewer): `generation u16 · token u32 · maxAgeMs u16 (200…2000) ·
/// heartbeatMs u16 (50…1000)`, 10 bytes. Sent every `heartbeatMs` while interactive, and at once after a generation
/// bump or an `INPUT_RESYNC`. `generation` changes when the Host invalidates every outstanding token (display or
/// window switch, reconnect, wake, blackout); `token` is unique within the session. The initializer clamps; the
/// decoder refuses values out of range.
public struct DarkoInputLease: DarkoWirePayload, Equatable, Sendable {
    public static let sub: UInt8 = 0x50
    public static let maxAgeRange: ClosedRange<UInt16> = 200 ... 2000
    public static let heartbeatRange: ClosedRange<UInt16> = 50 ... 1000

    public var generation: UInt16
    public var token: UInt32
    /// The token's age limit. The Viewer stamps with it for this long from receipt; the Host admits what it stamped
    /// for this long from issue plus the stamp's trip (`HostInputLeaseGate.transitHeadroomMs`), and counts the
    /// token's echo only within it.
    public private(set) var maxAgeMs: UInt16
    /// The Host's lease interval.
    public private(set) var heartbeatMs: UInt16

    public init(generation: UInt16, token: UInt32, maxAgeMs: UInt16, heartbeatMs: UInt16) {
        self.generation = generation
        self.token = token
        self.maxAgeMs = min(Self.maxAgeRange.upperBound, max(Self.maxAgeRange.lowerBound, maxAgeMs))
        self.heartbeatMs = min(Self.heartbeatRange.upperBound, max(Self.heartbeatRange.lowerBound, heartbeatMs))
    }

    /// `maxAgeMs` in microseconds.
    public var maxAgeUS: UInt64 { UInt64(maxAgeMs) * 1000 }

    init(wire r: inout DarkoByteReader) throws {
        try self.init(generation: r(), token: r(), maxAgeMs: r(in: Self.maxAgeRange),
                      heartbeatMs: r(in: Self.heartbeatRange))
    }

    func put(into w: inout DarkoByteWriter) { w(generation, token, maxAgeMs, heartbeatMs) }
}

// MARK: - 0x51 INPUT_STAMP

/// `0x51 INPUT_STAMP` (Viewer → Host): `generation u16 · token u32 · flags u8 (bit0 isRelease)`, 7 bytes. Sent
/// immediately ahead of the INPUT it vouches for, on the same ordered control stream. Captured synchronously when the
/// gesture or key is recognised, before any queue hop, and never re-stamped on retry or queue drain. Unknown flag
/// bits are ignored on decode.
public struct DarkoInputStamp: Equatable, Sendable {
    public var generation: UInt16
    public var token: UInt32
    /// The INPUT is a button up or key up.
    public var isRelease = false
}

extension DarkoInputStamp: DarkoWirePayload {
    public static let sub: UInt8 = 0x51

    init(wire r: inout DarkoByteReader) throws {
        try self.init(generation: r(), token: r(), isRelease: (r() as UInt8) & 1 != 0)
    }

    func put(into w: inout DarkoByteWriter) { w(generation, token, isRelease) }
}

// MARK: - 0x52 INPUT_RESYNC

/// `0x52 INPUT_RESYNC` (Viewer → Host): `generation u16 · token u32 · surfacePresentedSeq u32`, 10 bytes. Sent once
/// the Viewer, after a pause or a generation bump, holds a fresh `INPUT_LEASE` and has presented the current surface
/// (a newly painted frame, or the ordered checkpoint of an unchanged desktop) since receiving it. Its INPUT gate stays
/// closed until the Host's matching `INPUT_RESYNC_ACK` arrives; if the token aged out on the way, the Host answers
/// with a new generation's `INPUT_LEASE` instead, and the Viewer resyncs on that.
/// `surfacePresentedSeq` is never 0 from a conforming Viewer (the Host ignores a resync that carries 0).
public struct DarkoInputResync: Equatable, Sendable {
    public var generation: UInt16
    public var token: UInt32
    public var surfacePresentedSeq: UInt32
}

extension DarkoInputResync: DarkoWirePayload {
    public static let sub: UInt8 = 0x52

    init(wire r: inout DarkoByteReader) throws {
        try self.init(generation: r(), token: r(), surfacePresentedSeq: r())
    }

    func put(into w: inout DarkoByteWriter) { w(generation, token, surfacePresentedSeq) }
}

// MARK: - 0x53 INPUT_RESYNC_ACK

/// `0x53 INPUT_RESYNC_ACK` (Host → Viewer): `generation u16 · echoedToken u32 · surfacePresentedSeq u32`, 10 bytes.
/// Sent only when the Host accepted an `INPUT_RESYNC` as is, echoing its three fields, right after the fresh
/// `INPUT_LEASE` that acceptance issues. A resync on a token that had aged out gets a new generation's lease and no
/// ack. The Viewer reopens its gate on an ack that matches the resync it is still waiting on, and ignores any other.
public struct DarkoInputResyncAck: Equatable, Sendable {
    public var generation: UInt16
    public var echoedToken: UInt32
    public var surfacePresentedSeq: UInt32
}

extension DarkoInputResyncAck: DarkoWirePayload {
    public static let sub: UInt8 = 0x53

    public init(acking resync: DarkoInputResync) {
        self.init(generation: resync.generation, echoedToken: resync.token,
                  surfacePresentedSeq: resync.surfacePresentedSeq)
    }

    /// Whether this acks exactly `resync`.
    public func acks(_ resync: DarkoInputResync) -> Bool { self == DarkoInputResyncAck(acking: resync) }

    init(wire r: inout DarkoByteReader) throws {
        try self.init(generation: r(), echoedToken: r(), surfacePresentedSeq: r())
    }

    func put(into w: inout DarkoByteWriter) { w(generation, echoedToken, surfacePresentedSeq) }
}

// MARK: - 0x54 INPUT_LEASE_ACK

/// `0x54 INPUT_LEASE_ACK` (Viewer → Host): `generation u16 · token u32`, 6 bytes. The Viewer echoes every
/// `INPUT_LEASE` it receives, at once, whether its gate is open or not. The Host counts an echo of a token of its
/// current generation that is still within its age limit as the Viewer being reachable now; while this session holds
/// a button or key and none has come back for the age limit, the Host lets go of them itself.
public struct DarkoInputLeaseAck: DarkoWirePayload, Equatable, Sendable {
    public static let sub: UInt8 = 0x54

    public var generation: UInt16
    public var token: UInt32

    public init(generation: UInt16, token: UInt32) {
        self.generation = generation
        self.token = token
    }

    /// The echo of `lease`.
    public init(echoing lease: DarkoInputLease) {
        self.init(generation: lease.generation, token: lease.token)
    }

    init(wire r: inout DarkoByteReader) throws { try self.init(generation: r(), token: r()) }
    func put(into w: inout DarkoByteWriter) { w(generation, token) }
}
