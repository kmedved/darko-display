// Files go from the Viewer to the Host on the control stream. Acknowledgments bound how much sits ahead of input.

/// 0xA0 FILE_OFFER (Viewer → Host).
public struct DarkoFileOffer: DarkoWirePayload, Equatable, Sendable {
    public static let sub: UInt8 = 0xA0
    public static let maxNameBytes = 200
    public static let sizeRange: ClosedRange<UInt64> = 1 ... 200_000_000

    public enum Kind: UInt8, DarkoWireField, Sendable {
        case file = 0, image
    }

    public let id: UInt32
    public let size: UInt64
    public let kind: Kind
    public var leaseGeneration: UInt32
    public var leaseToken: UInt32
    public let name: String

    public init(id: UInt32, size: UInt64, kind: Kind, name: String, leaseGeneration: UInt32 = 0,
                leaseToken: UInt32 = 0) {
        self.id = id
        self.size = size
        self.kind = kind
        self.leaseGeneration = leaseGeneration
        self.leaseToken = leaseToken
        self.name = Self.boundedName(name)
    }

    private static func boundedName(_ name: String) -> String {
        guard name.utf8.count > maxNameBytes else { return name }
        let leaf = name.split(separator: "/").last ?? ""
        guard let dot = leaf.lastIndex(of: "."), dot != leaf.startIndex else {
            return DarkoUTF8.truncated(String(leaf), maxBytes: maxNameBytes)
        }
        let extensionWithDot = DarkoUTF8.truncated(String(leaf[dot...]), maxBytes: maxNameBytes - 1)
        return DarkoUTF8.truncated(String(leaf[..<dot]), maxBytes: maxNameBytes - extensionWithDot.utf8.count)
            + extensionWithDot
    }

    init(wire r: inout DarkoByteReader) throws {
        let id: UInt32 = try r(), size: UInt64 = try r(), kind: Kind = try r()
        let generation: UInt32 = try r(), token: UInt32 = try r()
        try self.init(id: id, size: size, kind: kind, name: r.string(maxBytes: Self.maxNameBytes),
                      leaseGeneration: generation, leaseToken: token)
    }

    func put(into w: inout DarkoByteWriter) {
        w(id, size, kind, leaseGeneration, leaseToken)
        w.string(name)
    }
}

/// 0xA1 FILE_STATE (Host → Viewer). The final acknowledgment carries the name as saved.
public struct DarkoFileState: DarkoWirePayload, Equatable, Sendable {
    public static let sub: UInt8 = 0xA1
    public static let maxNameBytes = 120

    public enum Status: UInt8, DarkoWireField, Sendable {
        case receiving = 0, saved, locked, notAllowed, notOffered, tooBig, noSpace, busy, late, cancelled, failed
    }

    public let id: UInt32
    public let status: Status
    public let received: UInt64
    public let name: String

    public init(id: UInt32, status: Status, received: UInt64 = 0, name: String = "") {
        self.id = id
        self.status = status
        self.received = received
        self.name = DarkoUTF8.truncated(name, maxBytes: Self.maxNameBytes)
    }

    init(wire r: inout DarkoByteReader) throws {
        try self.init(id: r(), status: r(), received: r(), name: r.string(maxBytes: Self.maxNameBytes))
    }

    func put(into w: inout DarkoByteWriter) {
        w(id, status, received)
        w.string(name)
    }
}

/// 0xA2 FILE_CHUNK (Viewer → Host).
public struct DarkoFileChunk: DarkoWirePayload, Equatable, Sendable {
    public static let sub: UInt8 = 0xA2
    public static let maxBytes = 16_384
    public static let windowBytes: UInt64 = 64 * 1024

    public let id: UInt32
    public let offset: UInt64
    public let bytes: [UInt8]

    public init?(id: UInt32, offset: UInt64, bytes: [UInt8]) {
        guard (1 ... Self.maxBytes).contains(bytes.count) else { return nil }
        self.id = id
        self.offset = offset
        self.bytes = bytes
    }

    init(wire r: inout DarkoByteReader) throws {
        let id: UInt32 = try r(), offset: UInt64 = try r()
        let count = try r(in: 1 ... UInt16(Self.maxBytes))
        self = try Self(id: id, offset: offset, bytes: Array(r.take(Int(count)))).orMalformed()
    }

    func put(into w: inout DarkoByteWriter) {
        w(id, offset, UInt16(bytes.count))
        w.bytes(bytes)
    }
}

/// 0xA3 FILE_CANCEL (Viewer → Host).
public struct DarkoFileCancel: DarkoWirePayload, Equatable, Sendable {
    public static let sub: UInt8 = 0xA3
    public let id: UInt32

    public init(id: UInt32) { self.id = id }

    init(wire r: inout DarkoByteReader) throws { try self.init(id: r()) }
    func put(into w: inout DarkoByteWriter) { w(id) }
}

/// 0xA4 FILE_ACTION (Viewer → Host).
public struct DarkoFileAction: DarkoWirePayload, Equatable, Sendable {
    public static let sub: UInt8 = 0xA4

    public enum Action: UInt8, DarkoWireField, Sendable {
        case copy = 0, copyPath, paste
    }

    public let seq: UInt16
    public let id: UInt32
    public let action: Action
    public var leaseGeneration: UInt32
    public var leaseToken: UInt32

    public init(seq: UInt16, id: UInt32, action: Action, leaseGeneration: UInt32 = 0, leaseToken: UInt32 = 0) {
        self.seq = seq
        self.id = id
        self.action = action
        self.leaseGeneration = leaseGeneration
        self.leaseToken = leaseToken
    }

    init(wire r: inout DarkoByteReader) throws {
        try self.init(seq: r(), id: r(), action: r(), leaseGeneration: r(), leaseToken: r())
    }

    func put(into w: inout DarkoByteWriter) { w(seq, id, action, leaseGeneration, leaseToken) }
}

/// 0xA5 FILE_ACTION_RESULT (Host → Viewer).
public struct DarkoFileActionResult: DarkoWirePayload, Equatable, Sendable {
    public static let sub: UInt8 = 0xA5

    public enum Status: UInt8, DarkoWireField, Sendable {
        case ok = 0, locked, notAllowed, notOffered, late, gone, noAccessibility, secureField, failed
    }

    public let seq: UInt16
    public let status: Status

    public init(seq: UInt16, status: Status) {
        self.seq = seq
        self.status = status
    }

    init(wire r: inout DarkoByteReader) throws { try self.init(seq: r(), status: r()) }
    func put(into w: inout DarkoByteWriter) { w(seq, status) }
}
