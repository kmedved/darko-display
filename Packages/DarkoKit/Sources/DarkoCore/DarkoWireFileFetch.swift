// What is copied on the Mac, to the Viewer (Get from Mac). The Viewer asks, the Host names the one item, and its bytes
// go only once the Viewer accepts that offer. The bytes ride the bulk stream (`DarkoFileBytes`), where they delay
// neither input nor sound; everything else is on the control stream. The two streams have no order between them.
import Foundation

/// 0xA6 FILE_COPIED_REQUEST (Viewer → Host): what is copied on the Mac now?
public struct DarkoFileCopiedRequest: DarkoWirePayload, Equatable, Sendable {
    public static let sub: UInt8 = 0xA6

    public let seq: UInt16
    public var leaseGeneration: UInt32
    public var leaseToken: UInt32

    public init(seq: UInt16, leaseGeneration: UInt32 = 0, leaseToken: UInt32 = 0) {
        self.seq = seq
        self.leaseGeneration = leaseGeneration
        self.leaseToken = leaseToken
    }

    init(wire r: inout DarkoByteReader) throws {
        try self.init(seq: r(), leaseGeneration: r(), leaseToken: r())
    }

    func put(into w: inout DarkoByteWriter) { w(seq, leaseGeneration, leaseToken) }
}

/// 0xA7 FILE_COPIED (Host → Viewer): the answer. `id`, `size`, `kind` and `name` describe the offer when `ready`.
public struct DarkoFileCopied: DarkoWirePayload, Equatable, Sendable {
    public static let sub: UInt8 = 0xA7
    public static let maxNameBytes = 200

    public enum Status: UInt8, DarkoWireField, Sendable, CaseIterable {
        case ready = 0, nothing, several, folder, badSize, denied, locked, notAllowed, notOffered, late, busy, failed
    }

    public let seq: UInt16
    public let status: Status
    public let id: UInt32
    public let size: UInt64
    public let kind: DarkoFileOffer.Kind
    public let name: String

    public init(seq: UInt16, status: Status, id: UInt32 = 0, size: UInt64 = 0, kind: DarkoFileOffer.Kind = .file,
                name: String = "") {
        self.seq = seq
        self.status = status
        self.id = id
        self.size = size
        self.kind = kind
        self.name = DarkoFileOffer.boundedName(name)
    }

    init(wire r: inout DarkoByteReader) throws {
        try self.init(seq: r(), status: r(), id: r(), size: r(), kind: r(),
                      name: r.string(maxBytes: Self.maxNameBytes))
    }

    func put(into w: inout DarkoByteWriter) {
        w(seq, status, id, size, kind)
        w.string(name)
    }
}

/// 0xA8 FILE_GET (Viewer → Host): send that offer's bytes. An offer is good once.
public struct DarkoFileGet: DarkoWirePayload, Equatable, Sendable {
    public static let sub: UInt8 = 0xA8

    public let id: UInt32
    public var leaseGeneration: UInt32
    public var leaseToken: UInt32

    public init(id: UInt32, leaseGeneration: UInt32 = 0, leaseToken: UInt32 = 0) {
        self.id = id
        self.leaseGeneration = leaseGeneration
        self.leaseToken = leaseToken
    }

    init(wire r: inout DarkoByteReader) throws {
        try self.init(id: r(), leaseGeneration: r(), leaseToken: r())
    }

    func put(into w: inout DarkoByteWriter) { w(id, leaseGeneration, leaseToken) }
}

/// 0xA9 FILE_GET_STATE (Host → Viewer): how that transfer ended. `sent`: every byte was acknowledged, and the file on
/// the Mac was still the one offered.
public struct DarkoFileGetState: DarkoWirePayload, Equatable, Sendable {
    public static let sub: UInt8 = 0xA9

    public enum Status: UInt8, DarkoWireField, Sendable, CaseIterable {
        case sent = 0, gone, changed, locked, notAllowed, notOffered, late, failed
    }

    public let id: UInt32
    public let status: Status

    public init(id: UInt32, status: Status) {
        self.id = id
        self.status = status
    }

    init(wire r: inout DarkoByteReader) throws { try self.init(id: r(), status: r()) }
    func put(into w: inout DarkoByteWriter) { w(id, status) }
}

/// 0xAA FILE_GET_ACK (Viewer → Host): every byte before `received` is written here.
public struct DarkoFileGetAck: DarkoWirePayload, Equatable, Sendable {
    public static let sub: UInt8 = 0xAA

    public let id: UInt32
    public let received: UInt64

    public init(id: UInt32, received: UInt64) {
        self.id = id
        self.received = received
    }

    init(wire r: inout DarkoByteReader) throws { try self.init(id: r(), received: r()) }
    func put(into w: inout DarkoByteWriter) { w(id, received) }
}

/// 0xAB FILE_GET_CANCEL (Viewer → Host): drops that offer, or stops its transfer.
public struct DarkoFileGetCancel: DarkoWirePayload, Equatable, Sendable {
    public static let sub: UInt8 = 0xAB
    public let id: UInt32

    public init(id: UInt32) { self.id = id }

    init(wire r: inout DarkoByteReader) throws { try self.init(id: r()) }
    func put(into w: inout DarkoByteWriter) { w(id) }
}

/// The bulk stream's `0x30 FILE_BYTES` (Host → Viewer): `id u32, offset u64`, then the bytes to the body's end.
public struct DarkoFileBytes: Equatable, Sendable {
    public static let maxBytes = 32 * 1024
    /// The most sent and not acknowledged yet: 5 MB/s at a 50 ms round trip.
    public static let windowBytes: UInt64 = 256 * 1024

    public let id: UInt32
    public let offset: UInt64
    public let bytes: Data

    /// Nil for no bytes, or more than `maxBytes`.
    public init?(id: UInt32, offset: UInt64, bytes: Data) {
        guard (1 ... Self.maxBytes).contains(bytes.count) else { return nil }
        self.id = id
        self.offset = offset
        self.bytes = bytes
    }

    public func encodeTLV() -> Data {
        var w = DarkoByteWriter()
        w(id, offset)
        return DarkoStream.encodeTLV(type: DarkoStreamType.fileBytes.rawValue, body: Data(w.bytes) + bytes)!
    }

    public static func decode(body: Data) -> Self? {
        var r = DarkoByteReader(Array(body.prefix(12))[...])
        guard let id: UInt32 = try? r(), let offset: UInt64 = try? r() else { return nil }
        return Self(id: id, offset: offset, bytes: Data(body.dropFirst(12)))
    }
}
