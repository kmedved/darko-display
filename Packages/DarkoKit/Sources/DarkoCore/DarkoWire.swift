// darko-display's additions to the Glass Act wire. Pure: no GlassAct import, so the codec is tested by `swift test`
// alone. The engine hooks in vendor/glassact carry the bytes this file makes, in a `DARKO_EXT` control TLV (type 0xDA,
// body `sub u8, payload…`). Each message's layout is on its type, here and in the DarkoWire*.swift files; `static let
// sub` is its number, and `DarkoExtMessage` dispatches on it. Bytes after the fields a build knows are ignored.
import Foundation

/// The numbers darko-display claims on the Glass Act wire.
public enum DarkoWire {
    /// HELLO caps bit. Only the Host's matters: the Viewer answers with `EXT_HELLO` instead of a HELLO_OK caps bit.
    public static let capsBit: UInt32 = 1 << 24
    /// The extension protocol version this build speaks (`EXT_HELLO.extVersion`).
    public static let extVersion: UInt8 = 1
    /// Upper bounds for AUDIO_STATE's strings, in UTF-8 bytes.
    public static let maxAudioLabelBytes = 64
    public static let maxAudioProblemBytes = 160

    /// Whether a Host's HELLO caps advertise darko-display's extensions.
    public static func hostSupportsExtensions(caps: UInt32) -> Bool { caps & capsBit != 0 }

    /// Audio codec ids carried in `EXT_HELLO` (and the stream's AUDIO_FORMAT).
    public enum Codec {
        public static let aacELD: UInt8 = 1
    }
}

/// `EXT_HELLO.features` bits.
public struct DarkoFeatures: OptionSet, Sendable, Hashable, DarkoWireField {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }
    public static let fidelity = DarkoFeatures(rawValue: 1 << 0)
    public static let audio = DarkoFeatures(rawValue: 1 << 1)
    /// `LOCK_STATE` / `UNLOCK_REQUEST` / `UNLOCK_RESULT` (Mac Auto-Unlock).
    public static let autoUnlock = DarkoFeatures(rawValue: 1 << 2)
    /// `OVERVIEW_*` and the bulk stream's (`0xDB`) `OVERVIEW_THUMB` (All Screens).
    public static let overview = DarkoFeatures(rawValue: 1 << 3)
    /// `WINDOW_AA_*` (per-window Aa).
    public static let windowAa = DarkoFeatures(rawValue: 1 << 4)
    /// `INPUT_LEASE` / `INPUT_STAMP` / `INPUT_RESYNC`: the Host refuses INPUT stamped with an expired token. Without
    /// it, INPUT is plain Glass Act and only the Viewer's stall gate holds stale input back.
    public static let inputLease = DarkoFeatures(rawValue: 1 << 5)
    /// `MENUBAR_*` and the bulk stream's (`0xDB`) `MENU_TREE` (the Mac's menu bar on the Viewer).
    public static let menuBar = DarkoFeatures(rawValue: 1 << 6)
    /// `CURTAIN_SET` / `CURTAIN_STATE` (the Mac's own screens dark while the Viewer sees them).
    public static let privacyCurtain = DarkoFeatures(rawValue: 1 << 7)
    /// The input lease's generation may stand across a capture-scale change (with `.inputLease`). The Viewer's half: it
    /// drops input mapped in a grid its engine has already left (a move or a press, checked at recognition and again
    /// right before the send, `ViewerController.dropsInputMappedInLeftGrid`), so nothing it mapped in the old picture's
    /// pixels reaches the Host after the new grid's HELLO_OK. The Host's half: an in-session rebuild that only rescales
    /// the capture keeps the generation, so the Viewer's gate stays open (`DarkoHostSession.keepsInputGeneration`).
    /// Without it in force every rebuild starts a new generation: an older Viewer would send old-grid coordinates under
    /// the kept one.
    public static let leaseAcrossRescale = DarkoFeatures(rawValue: 1 << 8)
    /// `AGENT_STATUS` / `AGENT_CONTROL` (an agent driving the Mac, and stopping it from the Viewer).
    public static let agentControl = DarkoFeatures(rawValue: 1 << 9)
    /// `APP_LIST_*` / `APP_LAUNCH*` and the bulk stream's (`0xDB`) `APP_LIST` (opening one of the Mac's apps).
    public static let appLaunch = DarkoFeatures(rawValue: 1 << 10)
    /// `HUMAN_TEXT_*` / `SECURE_INPUT_STATE` (Compose & Send).
    public static let humanText = DarkoFeatures(rawValue: 1 << 11)
    /// `REMOTE_MIC_*` (this device as the Mac's microphone).
    public static let remoteMic = DarkoFeatures(rawValue: 1 << 12)
    public static let fileDrop = DarkoFeatures(rawValue: 1 << 14)
    /// `FILE_COPIED*` / `FILE_GET*` and the bulk stream's (`0xDB`) `FILE_BYTES` (Get from Mac). Bit 15 is
    /// `pausesInputLease`.
    public static let fileFetch = DarkoFeatures(rawValue: 1 << 16)
    /// Everything this build implements. The features in force are the intersection of both `EXT_HELLO`s.
    public static let all: DarkoFeatures = [.fidelity, .audio, .autoUnlock, .overview, .windowAa, .inputLease,
                                            .menuBar, .privacyCurtain, .leaseAcrossRescale, .agentControl, .appLaunch,
                                            .humanText, .remoteMic, .fileDrop, .fileFetch]
}

/// `0x01 EXT_HELLO` (both directions): `extVersion u8, features u32, nCodecs u8, codec u8 × n`.
public struct DarkoExtHello: DarkoWirePayload, Equatable, Sendable {
    public static let sub: UInt8 = 0x01

    public var extVersion: UInt8
    public var features: DarkoFeatures
    public var codecs: [UInt8]

    public init(extVersion: UInt8 = DarkoWire.extVersion, features: DarkoFeatures = .all,
                codecs: [UInt8] = [DarkoWire.Codec.aacELD]) {
        self.extVersion = extVersion
        self.features = features
        self.codecs = Array(codecs.prefix(Int(UInt8.max)))
    }

    init(wire r: inout DarkoByteReader) throws {
        extVersion = try r()
        features = try r()
        let count: UInt8 = try r()
        codecs = Array(try r.take(Int(count)))
    }

    func put(into w: inout DarkoByteWriter) {
        w(extVersion, features, UInt8(codecs.count))
        w.bytes(codecs)
    }
}

/// `0x02 FIDELITY_SET` (Viewer → Host): `mode u8, maxVideoKbps u32, maxTileKbps u32, captureScalePct u8,
/// flags u8 (bit0 holdVideo)`. The Compressed parameters travel with every mode (zeros mean automatic).
public struct DarkoFidelitySet: DarkoWirePayload, Equatable, Sendable {
    public static let sub: UInt8 = 0x02

    public var mode: FidelityMode
    public var params: CompressedParams

    public init(mode: FidelityMode, params: CompressedParams = .automatic) {
        self.mode = mode
        self.params = params
    }

    init(wire r: inout DarkoByteReader) throws {
        mode = try r()
        params = try CompressedParams(maxVideoKbps: r(), maxTileKbps: r(), captureScalePct: r(),
                                      holdVideo: (r() as UInt8) & 1 != 0)
    }

    func put(into w: inout DarkoByteWriter) {
        w(mode, params.maxVideoKbps, params.maxTileKbps, params.captureScalePct, params.holdVideo)
    }
}

/// What the Viewer asks for in `AUDIO_SET`.
public enum AudioRequestSource: UInt8, Sendable, CaseIterable, DarkoWireField {
    case followSharedContent = 0
    case wholeMac = 1
}

/// `0x10 AUDIO_SET` (Viewer → Host): `enabled u8, source u8`.
public struct DarkoAudioSet: DarkoWirePayload, Equatable, Sendable {
    public static let sub: UInt8 = 0x10

    public var enabled: Bool
    public var source: AudioRequestSource

    public init(enabled: Bool, source: AudioRequestSource = .followSharedContent) {
        self.enabled = enabled
        self.source = source
    }

    init(wire r: inout DarkoByteReader) throws { try self.init(enabled: r(), source: r()) }
    func put(into w: inout DarkoByteWriter) { w(enabled, source) }
}

/// `AUDIO_STATE.status`.
public enum AudioCaptureStatus: UInt8, Sendable, CaseIterable, DarkoWireField {
    case off = 0, starting = 1, capturing = 2, failed = 3, locked = 4
}

/// `AUDIO_STATE.source`: what the Host is actually capturing.
public enum AudioCaptureSource: UInt8, Sendable, CaseIterable, DarkoWireField {
    case desktop = 0, app = 1, test = 2
}

/// `0x11 AUDIO_STATE` (Host → Viewer): `status u8, source u8, epoch u16, labelLen u8 + label (≤64 B),
/// problemLen u8 + problem (≤160 B)`. Strings are UTF-8; longer ones are cut at a character boundary.
public struct DarkoAudioState: DarkoWirePayload, Equatable, Sendable {
    public static let sub: UInt8 = 0x11

    public var status: AudioCaptureStatus
    public var source: AudioCaptureSource
    public var epoch: UInt16
    public private(set) var label: String
    public private(set) var problem: String

    public init(status: AudioCaptureStatus, source: AudioCaptureSource, epoch: UInt16, label: String = "",
                problem: String = "") {
        self.status = status
        self.source = source
        self.epoch = epoch
        self.label = DarkoUTF8.truncated(label, maxBytes: DarkoWire.maxAudioLabelBytes)
        self.problem = DarkoUTF8.truncated(problem, maxBytes: DarkoWire.maxAudioProblemBytes)
    }

    init(wire r: inout DarkoByteReader) throws {
        try self.init(status: r(), source: r(), epoch: r(), label: r.string(maxBytes: DarkoWire.maxAudioLabelBytes),
                      problem: r.string(maxBytes: DarkoWire.maxAudioProblemBytes))
    }

    func put(into w: inout DarkoByteWriter) {
        w(status, source, epoch)
        w.string(label)
        w.string(problem)
    }
}

/// One `DARKO_EXT` message. Unknown sub-ops are kept as `.unknown` (forward compatibility: a newer peer's message
/// is ignored, never fatal).
public enum DarkoExtMessage: Equatable, Sendable {
    case extHello(DarkoExtHello)
    case fidelitySet(DarkoFidelitySet)
    case fidelityState(FidelityState)
    case audioSet(DarkoAudioSet)
    case audioState(DarkoAudioState)
    case lockState(DarkoLockState)
    /// Prints as `<redacted>` (`DarkoUnlockRequest`); always 262 payload bytes, whatever the password's length.
    case unlockRequest(DarkoUnlockRequest)
    case unlockResult(DarkoUnlockResult)
    case overviewRequest(DarkoOverviewRequest)
    case overviewState(DarkoOverviewState)
    case overviewCancel(DarkoOverviewCancel)
    case windowAaSet(DarkoWindowAaSet)
    case windowAaState(DarkoWindowAaState)
    case windowAaCaps(DarkoWindowAaCaps)
    case inputLease(DarkoInputLease)
    case inputStamp(DarkoInputStamp)
    case inputResync(DarkoInputResync)
    case inputResyncAck(DarkoInputResyncAck)
    case inputLeaseAck(DarkoInputLeaseAck)
    case menuBarRequest(DarkoMenuBarRequest)
    /// Inline only when small (`DarkoMenuWire.route`); a larger tree's same payload rides the bulk stream.
    case menuBarTree(DarkoMenuBarTree)
    case menuBarInvoke(DarkoMenuBarInvoke)
    case menuBarResult(DarkoMenuBarResult)
    case curtainSet(DarkoCurtainSet)
    case curtainState(DarkoCurtainState)
    case agentStatus(DarkoAgentStatus)
    case agentControl(DarkoAgentControl)
    case appListRequest(DarkoAppListRequest)
    /// Inline only when small (`DarkoAppList.route`), as `menuBarTree`.
    case appList(DarkoAppList)
    case appLaunch(DarkoAppLaunch)
    case appLaunchResult(DarkoAppLaunchResult)
    case humanTextSend(DarkoHumanTextSend)
    case humanTextResult(DarkoHumanTextResult)
    case secureInputState(DarkoSecureInputState)
    case remoteMicCaps(DarkoRemoteMicCaps)
    case remoteMicStart(DarkoRemoteMicStart)
    case remoteMicState(DarkoRemoteMicState)
    case remoteMicAudio(DarkoRemoteMicAudio)
    case remoteMicStop(DarkoRemoteMicStop)
    case fileOffer(DarkoFileOffer)
    case fileState(DarkoFileState)
    case fileChunk(DarkoFileChunk)
    case fileCancel(DarkoFileCancel)
    case fileAction(DarkoFileAction)
    case fileActionResult(DarkoFileActionResult)
    case fileCopiedRequest(DarkoFileCopiedRequest)
    case fileCopied(DarkoFileCopied)
    case fileGet(DarkoFileGet)
    case fileGetState(DarkoFileGetState)
    case fileGetAck(DarkoFileGetAck)
    case fileGetCancel(DarkoFileGetCancel)
    case unknown(sub: UInt8, body: [UInt8])

    private var payload: any DarkoWirePayload {
        switch self {
        case let .extHello(m): m
        case let .fidelitySet(m): m
        case let .fidelityState(m): m
        case let .audioSet(m): m
        case let .audioState(m): m
        case let .lockState(m): m
        case let .unlockRequest(m): m
        case let .unlockResult(m): m
        case let .overviewRequest(m): m
        case let .overviewState(m): m
        case let .overviewCancel(m): m
        case let .windowAaSet(m): m
        case let .windowAaState(m): m
        case let .windowAaCaps(m): m
        case let .inputLease(m): m
        case let .inputStamp(m): m
        case let .inputResync(m): m
        case let .inputResyncAck(m): m
        case let .inputLeaseAck(m): m
        case let .menuBarRequest(m): m
        case let .menuBarTree(m): m
        case let .menuBarInvoke(m): m
        case let .menuBarResult(m): m
        case let .curtainSet(m): m
        case let .curtainState(m): m
        case let .agentStatus(m): m
        case let .agentControl(m): m
        case let .appListRequest(m): m
        case let .appList(m): m
        case let .appLaunch(m): m
        case let .appLaunchResult(m): m
        case let .humanTextSend(m): m
        case let .humanTextResult(m): m
        case let .secureInputState(m): m
        case let .remoteMicCaps(m): m
        case let .remoteMicStart(m): m
        case let .remoteMicState(m): m
        case let .remoteMicAudio(m): m
        case let .remoteMicStop(m): m
        case let .fileOffer(m): m
        case let .fileState(m): m
        case let .fileChunk(m): m
        case let .fileCancel(m): m
        case let .fileAction(m): m
        case let .fileActionResult(m): m
        case let .fileCopiedRequest(m): m
        case let .fileCopied(m): m
        case let .fileGet(m): m
        case let .fileGetState(m): m
        case let .fileGetAck(m): m
        case let .fileGetCancel(m): m
        case .unknown: preconditionFailure("an unknown message has only its bytes")
        }
    }

    public var sub: UInt8 {
        if case let .unknown(sub, _) = self { return sub }
        return type(of: payload).sub
    }

    /// The bytes after `sub`.
    public func encodePayload() -> [UInt8] {
        if case let .unknown(_, body) = self { return body }
        return payload.encodePayload()
    }

    /// Decodes one sub-op's payload. Fields after the ones this build knows are ignored (a newer peer may append
    /// fields); a short payload, an out-of-range enum value or a boolean other than 0/1 is malformed (nil).
    public static func decode(sub: UInt8, payload: ArraySlice<UInt8>) -> DarkoExtMessage? {
        var r = DarkoByteReader(payload)
        return try? read(sub: sub, from: &r)
    }

    private static func read(sub: UInt8, from r: inout DarkoByteReader) throws -> DarkoExtMessage {
        switch sub {
        case DarkoExtHello.sub: try .extHello(.init(wire: &r))
        case DarkoFidelitySet.sub: try .fidelitySet(.init(wire: &r))
        case FidelityState.sub: try .fidelityState(.init(wire: &r))
        case DarkoAudioSet.sub: try .audioSet(.init(wire: &r))
        case DarkoAudioState.sub: try .audioState(.init(wire: &r))
        case DarkoLockState.sub: try .lockState(.init(wire: &r))
        case DarkoUnlockRequest.sub: try .unlockRequest(.init(wire: &r))
        case DarkoUnlockResult.sub: try .unlockResult(.init(wire: &r))
        case DarkoOverviewRequest.sub: try .overviewRequest(.init(wire: &r))
        case DarkoOverviewState.sub: try .overviewState(.init(wire: &r))
        case DarkoOverviewCancel.sub: try .overviewCancel(.init(wire: &r))
        case DarkoWindowAaSet.sub: try .windowAaSet(.init(wire: &r))
        case DarkoWindowAaState.sub: try .windowAaState(.init(wire: &r))
        case DarkoWindowAaCaps.sub: try .windowAaCaps(.init(wire: &r))
        case DarkoInputLease.sub: try .inputLease(.init(wire: &r))
        case DarkoInputStamp.sub: try .inputStamp(.init(wire: &r))
        case DarkoInputResync.sub: try .inputResync(.init(wire: &r))
        case DarkoInputResyncAck.sub: try .inputResyncAck(.init(wire: &r))
        case DarkoInputLeaseAck.sub: try .inputLeaseAck(.init(wire: &r))
        case DarkoMenuBarRequest.sub: try .menuBarRequest(.init(wire: &r))
        case DarkoMenuBarTree.sub: try .menuBarTree(.init(wire: &r))
        case DarkoMenuBarInvoke.sub: try .menuBarInvoke(.init(wire: &r))
        case DarkoMenuBarResult.sub: try .menuBarResult(.init(wire: &r))
        case DarkoCurtainSet.sub: try .curtainSet(.init(wire: &r))
        case DarkoCurtainState.sub: try .curtainState(.init(wire: &r))
        case DarkoAgentStatus.sub: try .agentStatus(.init(wire: &r))
        case DarkoAgentControl.sub: try .agentControl(.init(wire: &r))
        case DarkoAppListRequest.sub: try .appListRequest(.init(wire: &r))
        case DarkoAppList.sub: try .appList(.init(wire: &r))
        case DarkoAppLaunch.sub: try .appLaunch(.init(wire: &r))
        case DarkoAppLaunchResult.sub: try .appLaunchResult(.init(wire: &r))
        case DarkoHumanTextSend.sub: try .humanTextSend(.init(wire: &r))
        case DarkoHumanTextResult.sub: try .humanTextResult(.init(wire: &r))
        case DarkoSecureInputState.sub: try .secureInputState(.init(wire: &r))
        case DarkoRemoteMicCaps.sub: try .remoteMicCaps(.init(wire: &r))
        case DarkoRemoteMicStart.sub: try .remoteMicStart(.init(wire: &r))
        case DarkoRemoteMicState.sub: try .remoteMicState(.init(wire: &r))
        case DarkoRemoteMicAudio.sub: try .remoteMicAudio(.init(wire: &r))
        case DarkoRemoteMicStop.sub: try .remoteMicStop(.init(wire: &r))
        case DarkoFileOffer.sub: try .fileOffer(.init(wire: &r))
        case DarkoFileState.sub: try .fileState(.init(wire: &r))
        case DarkoFileChunk.sub: try .fileChunk(.init(wire: &r))
        case DarkoFileCancel.sub: try .fileCancel(.init(wire: &r))
        case DarkoFileAction.sub: try .fileAction(.init(wire: &r))
        case DarkoFileActionResult.sub: try .fileActionResult(.init(wire: &r))
        case DarkoFileCopiedRequest.sub: try .fileCopiedRequest(.init(wire: &r))
        case DarkoFileCopied.sub: try .fileCopied(.init(wire: &r))
        case DarkoFileGet.sub: try .fileGet(.init(wire: &r))
        case DarkoFileGetState.sub: try .fileGetState(.init(wire: &r))
        case DarkoFileGetAck.sub: try .fileGetAck(.init(wire: &r))
        case DarkoFileGetCancel.sub: try .fileGetCancel(.init(wire: &r))
        default: .unknown(sub: sub, body: Array(r.rest()))
        }
    }
}

// MARK: - Fields

/// Bytes no conforming peer sends: short, out of range, or not UTF-8.
struct DarkoWireMalformed: Error {}

extension Optional {
    func orMalformed() throws -> Wrapped {
        guard let self else { throw DarkoWireMalformed() }
        return self
    }
}

/// One fixed-size field of a message: little-endian integers, 0/1 booleans, raw-value enums and option sets.
public protocol DarkoWireField {
    init(wire r: inout DarkoByteReader) throws
    func put(into w: inout DarkoByteWriter)
}

extension DarkoWireField where Self: FixedWidthInteger {
    public init(wire r: inout DarkoByteReader) throws {
        self = try r.take(Self.bitWidth / 8).reversed().reduce(0) { $0 << 8 | Self($1) }
    }

    public func put(into w: inout DarkoByteWriter) { withUnsafeBytes(of: littleEndian) { w.bytes($0) } }
}

extension UInt8: DarkoWireField {}
extension UInt16: DarkoWireField {}
extension UInt32: DarkoWireField {}
extension UInt64: DarkoWireField {}
extension Int32: DarkoWireField {}

extension Bool: DarkoWireField {
    public init(wire r: inout DarkoByteReader) throws { self = try r(in: 0 ... 1 as ClosedRange<UInt8>) == 1 }
    public func put(into w: inout DarkoByteWriter) { w(UInt8(self ? 1 : 0)) }
}

extension DarkoWireField where Self: RawRepresentable, RawValue: DarkoWireField {
    public init(wire r: inout DarkoByteReader) throws { self = try Self(rawValue: r()).orMalformed() }
    public func put(into w: inout DarkoByteWriter) { w(rawValue) }
}

/// One `DARKO_EXT` sub-op's payload. Arguments are evaluated left to right, so an `init(wire:)` that passes `r()` to
/// a memberwise initializer reads the fields in the order written there.
protocol DarkoWirePayload {
    static var sub: UInt8 { get }
    init(wire r: inout DarkoByteReader) throws
    func put(into w: inout DarkoByteWriter)
}

extension DarkoWirePayload {
    func encodePayload() -> [UInt8] {
        var w = DarkoByteWriter()
        put(into: &w)
        return w.bytes
    }

    /// Where a payload that may be large goes, and its bytes (`DarkoMenuWire.channel`): the `DARKO_EXT` payload when it
    /// fits inline, else the whole bulk TLV of `type`. Nil only for a payload over the 64 KiB body cap.
    func route(bulk type: DarkoStreamType) -> DarkoBulkRoute? {
        let payload = encodePayload()
        switch DarkoMenuWire.channel(forPayloadCount: payload.count) {
        case .control: return .control(payload: payload)
        case .bulk: return DarkoStream.encodeTLV(type: type.rawValue, body: Data(payload)).map { .bulk(tlv: $0) }
        }
    }
}

/// How a `MENUBAR_TREE` or an `APP_LIST` goes out.
public enum DarkoBulkRoute: Equatable, Sendable {
    /// `DARKO_EXT` with its sub byte and this payload, on the control stream.
    case control(payload: [UInt8])
    /// This whole TLV, on the bulk stream.
    case bulk(tlv: Data)
}

// MARK: - Bytes

/// Little-endian writer: `w(a, b, c)` appends the fields in order.
public struct DarkoByteWriter {
    public private(set) var bytes: [UInt8] = []

    public init() {}

    public mutating func callAsFunction<each Field: DarkoWireField>(_ fields: repeat each Field) {
        repeat (each fields).put(into: &self)
    }

    public mutating func bytes(_ b: some Sequence<UInt8>) { bytes.append(contentsOf: b) }

    /// `len u8 + UTF-8 bytes`; the caller has already bounded the string.
    public mutating func string(_ s: String) {
        let utf8 = s.utf8.prefix(Int(UInt8.max))
        self(UInt8(utf8.count))
        bytes(utf8)
    }

    /// LEB128, at most 4 bytes (Glass Act's TLV length).
    public mutating func varint(_ v: UInt32) {
        precondition(v < (1 << 28), "varint value exceeds 4-byte LEB128 range")
        var rest = v
        while rest > 0x7F {
            bytes.append(UInt8(rest & 0x7F) | 0x80)
            rest >>= 7
        }
        bytes.append(UInt8(rest))
    }
}

/// Checked little-endian reader: `r()` reads the next field, of the type the context asks for. Every read past the
/// end throws, so a short payload can never trap.
public struct DarkoByteReader {
    private var data: ArraySlice<UInt8>

    public init(_ data: ArraySlice<UInt8>) { self.data = data }

    public var isAtEnd: Bool { data.isEmpty }

    public mutating func callAsFunction<Field: DarkoWireField>() throws -> Field { try Field(wire: &self) }

    /// A field a peer may only send within `range`.
    public mutating func callAsFunction<Field: DarkoWireField & Comparable>(in range: ClosedRange<Field>) throws
        -> Field {
        let value: Field = try self()
        guard range.contains(value) else { throw DarkoWireMalformed() }
        return value
    }

    public mutating func take(_ n: Int) throws -> ArraySlice<UInt8> {
        guard n >= 0, data.count >= n else { throw DarkoWireMalformed() }
        defer { data.removeFirst(n) }
        return data.prefix(n)
    }

    /// Everything not read yet.
    public mutating func rest() -> ArraySlice<UInt8> {
        defer { data = [] }
        return data
    }

    /// `len u8 + UTF-8`, at most `maxBytes`.
    public mutating func string(maxBytes: Int) throws -> String {
        let count: UInt8 = try self()
        guard count <= maxBytes else { throw DarkoWireMalformed() }
        return try utf8(Int(count))
    }

    /// `n` bytes of UTF-8.
    public mutating func utf8(_ n: Int) throws -> String {
        let raw = try take(n)
        // `String(validating:)` is macOS 15+; decoding repairs bad sequences, so changed bytes mean invalid.
        let s = String(decoding: raw, as: UTF8.self)
        guard s.utf8.elementsEqual(raw) else { throw DarkoWireMalformed() }
        return s
    }

    /// LEB128, at most 4 bytes. An overlong encoding (a last byte of 0 after the first) is malformed.
    public mutating func varint() throws -> UInt32 {
        var value: UInt32 = 0
        for i in 0 ..< 4 {
            let b: UInt8 = try self()
            value |= UInt32(b & 0x7F) << (7 * i)
            if b & 0x80 == 0 {
                guard i == 0 || b != 0 else { break }
                return value
            }
        }
        throw DarkoWireMalformed()
    }
}

enum DarkoUTF8 {
    /// `s` cut to at most `maxBytes` UTF-8 bytes, never inside a character.
    static func truncated(_ s: String, maxBytes: Int) -> String {
        guard s.utf8.count > maxBytes else { return s }
        var out = ""
        var used = 0
        for ch in s {
            let n = ch.utf8.count
            guard used + n <= maxBytes else { break }
            out.append(ch)
            used += n
        }
        return out
    }
}
