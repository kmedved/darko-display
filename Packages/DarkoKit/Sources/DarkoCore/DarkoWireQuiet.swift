// `DARKO_EXT` sub-ops for keeping the Mac's speakers quiet during remote audio capture.

/// `0x98 QUIET_SET` (Viewer → Host): `enabled u8 (bool)`.
public struct DarkoQuietSet: DarkoWirePayload, Equatable, Sendable {
    public static let sub: UInt8 = 0x98
    public var enabled: Bool

    public init(enabled: Bool) { self.enabled = enabled }
    init(wire r: inout DarkoByteReader) throws { try self.init(enabled: r()) }
    func put(into w: inout DarkoByteWriter) { w(enabled) }
}

public enum DarkoQuietStatus: UInt8, Sendable, CaseIterable, DarkoWireField {
    case off = 0
    case muted = 1
    case waiting = 2
    case unsupported = 3
    case headphones = 4
    case overridden = 5
    case notAllowed = 6
    case failed = 7
}

/// `0x99 QUIET_STATE` (Host → Viewer): `status u8 · deviceName str8 (≤64 B)`.
public struct DarkoQuietState: DarkoWirePayload, Equatable, Sendable {
    public static let sub: UInt8 = 0x99
    public static let maxDeviceNameBytes = 64
    public var status: DarkoQuietStatus
    public private(set) var deviceName: String

    public init(status: DarkoQuietStatus, deviceName: String = "") {
        self.status = status
        self.deviceName = DarkoUTF8.truncated(deviceName, maxBytes: Self.maxDeviceNameBytes)
    }

    init(wire r: inout DarkoByteReader) throws {
        try self.init(status: r(), deviceName: r.string(maxBytes: Self.maxDeviceNameBytes))
    }

    func put(into w: inout DarkoByteWriter) {
        w(status)
        w.string(deviceName)
    }
}
