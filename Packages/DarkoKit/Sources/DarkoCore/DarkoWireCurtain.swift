// `DARKO_EXT` sub-ops for the Privacy Curtain, which darkens the Mac's own screens while the Viewer keeps seeing them
// (the curtain windows are left out of capture).

// MARK: - 0x70 CURTAIN_SET

/// `0x70 CURTAIN_SET` (Viewer → Host): `seq u16 · enabled u8 (bool) · hideLocalCursor u8 (bool)`, 4 bytes.
public struct DarkoCurtainSet: DarkoWirePayload, Equatable, Sendable {
    public static let sub: UInt8 = 0x70

    /// Echoed by the `CURTAIN_STATE` that answers it.
    public var seq: UInt16
    public var enabled: Bool
    /// Hide the Mac's own pointer under the curtain too.
    public var hideLocalCursor: Bool

    public init(seq: UInt16, enabled: Bool, hideLocalCursor: Bool = true) {
        self.seq = seq
        self.enabled = enabled
        self.hideLocalCursor = hideLocalCursor
    }

    init(wire r: inout DarkoByteReader) throws { try self.init(seq: r(), enabled: r(), hideLocalCursor: r()) }
    func put(into w: inout DarkoByteWriter) { w(seq, enabled, hideLocalCursor) }
}

// MARK: - 0x71 CURTAIN_STATE

/// `CURTAIN_STATE.status`.
public enum DarkoCurtainStatus: UInt8, Sendable, CaseIterable, DarkoWireField {
    case off = 0
    case active = 1
    /// Screen Recording is missing, so the capture exclusion can't be set or checked.
    case noPermission = 2
    /// Up, with the Mac's lock screen above it.
    case locked = 3
    /// The exclusion couldn't be applied (a filter from the system picker, say).
    case unsupported = 4
    /// Up, covering Glass Act's virtual-display mirror set.
    case virtualDisplay = 5
    /// Someone unlocked at the Mac: down for the rest of the session.
    case takenBack = 6
    case disabledOnHost = 7
    /// A view-only key or an agent.
    case notAllowed = 8
    /// The session ended: waiting out the grace period or the lock before lifting.
    case liftPending = 9
}

/// `CURTAIN_STATE.flags`. Unknown bits are ignored on decode.
public struct DarkoCurtainFlags: OptionSet, Sendable, Hashable, DarkoWireField {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let cursorHidden = DarkoCurtainFlags(rawValue: 1 << 0)
    public static let cursorHideUnavailable = DarkoCurtainFlags(rawValue: 1 << 1)
    /// No Accessibility: the Host can't see local keys (clicks still lock).
    public static let localKeysUnobserved = DarkoCurtainFlags(rawValue: 1 << 2)
    /// A key or click at the Mac locks it.
    public static let locksOnLocalInput = DarkoCurtainFlags(rawValue: 1 << 3)
    /// The Mac locks before the curtain lifts.
    public static let locksOnLift = DarkoCurtainFlags(rawValue: 1 << 4)
    /// Only logged, never shown (test hosts, the CLI).
    public static let dryRun = DarkoCurtainFlags(rawValue: 1 << 5)
    /// The Host was restarted by its watchdog since the last curtain.
    public static let recoveredByWatchdog = DarkoCurtainFlags(rawValue: 1 << 6)
    public static let known: DarkoCurtainFlags = [.cursorHidden, .cursorHideUnavailable, .localKeysUnobserved,
                                                  .locksOnLocalInput, .locksOnLift, .dryRun, .recoveredByWatchdog]
}

/// `0x71 CURTAIN_STATE` (Host → Viewer): `seq u16 (echoes the last CURTAIN_SET; 0 if unsolicited) · active u8 (bool)
/// · status u8 · flags u8 · epoch u16 (counts raises) · screens u8`, 8 bytes. `active` is reported only once the
/// capture exclusion is confirmed, so the Viewer's picture never goes black.
public struct DarkoCurtainState: DarkoWirePayload, Equatable, Sendable {
    public static let sub: UInt8 = 0x71

    public var seq: UInt16
    public var active: Bool
    public var status: DarkoCurtainStatus
    public var flags: DarkoCurtainFlags
    public var epoch: UInt16
    /// How many screens it covers.
    public var screens: UInt8

    public init(seq: UInt16 = 0, active: Bool, status: DarkoCurtainStatus, flags: DarkoCurtainFlags = [],
                epoch: UInt16 = 0, screens: UInt8 = 0) {
        self.seq = seq
        self.active = active
        self.status = status
        self.flags = flags.intersection(.known)
        self.epoch = epoch
        self.screens = screens
    }

    init(wire r: inout DarkoByteReader) throws {
        try self.init(seq: r(), active: r(), status: r(), flags: r(), epoch: r(), screens: r())
    }

    func put(into w: inout DarkoByteWriter) { w(seq, active, status, flags, epoch, screens) }
}
