// darko-display's additions to the Glass Act wire (engine blueprint §1, §3). Pure: no GlassAct import, so the
// codec is tested by `swift test` alone. The engine hooks in vendor/glassact carry the bytes this file makes:
// a `DARKO_EXT` control TLV (type 0xDA, body `sub u8, payload…`) and a Host-opened stream whose first byte is 0xDA.

/// The numbers darko-display claims on the Glass Act wire.
public enum DarkoWire {
    /// HELLO caps bit. Only the Host's matters: the Viewer answers with `EXT_HELLO` instead of a HELLO_OK caps bit.
    public static let capsBit: UInt32 = 1 << 24
    /// The `DARKO_EXT` control TLV type.
    public static let controlTLVType: UInt8 = 0xDA
    /// The first byte of the Host-opened darko stream (never `0x56` video, never `0x01` control HELLO).
    public static let streamPreamble: UInt8 = 0xDA
    /// The extension protocol version this build speaks (`EXT_HELLO.extVersion`).
    public static let extVersion: UInt8 = 1
    /// Upper bounds for AUDIO_STATE's strings, in UTF-8 bytes.
    public static let maxAudioLabelBytes = 64
    public static let maxAudioProblemBytes = 160

    /// Whether a Host's HELLO caps advertise darko-display's extensions.
    public static func hostSupportsExtensions(caps: UInt32) -> Bool { caps & capsBit != 0 }

    /// `DARKO_EXT` sub-ops (§3). `0x20–0x7F` are reserved for M2/M3; `0x80–0xFF` are experimental.
    public enum Sub {
        public static let extHello: UInt8 = 0x01
        public static let fidelitySet: UInt8 = 0x02
        public static let fidelityState: UInt8 = 0x03
        public static let audioSet: UInt8 = 0x10
        public static let audioState: UInt8 = 0x11
        // M2 productivity extras (extras blueprint §1.2). Layouts in `DarkoWireProductivity.swift`.
        public static let lockState: UInt8 = 0x20
        public static let unlockRequest: UInt8 = 0x21
        public static let unlockResult: UInt8 = 0x22
        public static let overviewRequest: UInt8 = 0x30
        public static let overviewState: UInt8 = 0x31
        public static let overviewCancel: UInt8 = 0x32
        public static let windowAaSet: UInt8 = 0x40
        public static let windowAaState: UInt8 = 0x41
        public static let windowAaCaps: UInt8 = 0x42
        // Host-issued input freshness lease (`DarkoFeatures.inputLease`). Layouts in `DarkoWireInputLease.swift`.
        public static let inputLease: UInt8 = 0x50
        public static let inputStamp: UInt8 = 0x51
        public static let inputResync: UInt8 = 0x52
        public static let inputResyncAck: UInt8 = 0x53
        public static let inputLeaseAck: UInt8 = 0x54
        // M3 Mac menu bar (`DarkoFeatures.menuBar`). Layouts in `DarkoWireMenuBar.swift`.
        public static let menuBarRequest: UInt8 = 0x60
        public static let menuBarTree: UInt8 = 0x61
        public static let menuBarInvoke: UInt8 = 0x62
        public static let menuBarResult: UInt8 = 0x63
        // M3 Privacy Curtain (`DarkoFeatures.privacyCurtain`). Layouts in `DarkoWireCurtain.swift`.
        public static let curtainSet: UInt8 = 0x70
        public static let curtainState: UInt8 = 0x71
        /// M2/M3 numbers; the ones above are claimed, the rest of the range still decodes to `.unknown`.
        public static let reserved: ClosedRange<UInt8> = 0x20 ... 0x7F
        public static let experimental: ClosedRange<UInt8> = 0x80 ... 0xFF
    }

    /// Audio codec ids carried in `EXT_HELLO` (and the stream's AUDIO_FORMAT).
    public enum Codec {
        public static let aacELD: UInt8 = 1
    }

    /// A whole control TLV: `type 0xDA | len varint (LEB128) | sub | payload`. The engine's own `sendControl`
    /// frames `.darkoExtension(sub:body:)` the same way; this is for tests and tools.
    public static func encodeControlTLV(sub: UInt8, payload: [UInt8]) -> [UInt8] {
        var w = DarkoByteWriter()
        w.u8(controlTLVType)
        w.varint(UInt32(payload.count + 1))
        w.u8(sub)
        w.bytes(payload)
        return w.bytes
    }

    /// Parses exactly one whole `DARKO_EXT` TLV (type, length, body; nothing after it). Nil when the type is not
    /// 0xDA, the framing is wrong, or the body is malformed (an empty body included).
    public static func decodeControlTLV(_ bytes: [UInt8]) -> DarkoExtMessage? {
        var r = DarkoByteReader(bytes[...])
        guard r.u8() == controlTLVType, let len = r.varint(), let body = r.take(Int(len)), r.isAtEnd else {
            return nil
        }
        return DarkoExtMessage.decode(body: Array(body))
    }
}

/// `EXT_HELLO.features` bits.
public struct DarkoFeatures: OptionSet, Sendable, Hashable {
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
    /// The input lease's generation may stand across a capture-scale change (Wave 10C; with `.inputLease`). The
    /// Viewer's half: it drops input mapped in a grid its engine has already left (a move or a press, checked at
    /// recognition and again right before the send, `ViewerController.dropsInputMappedInLeftGrid`), so nothing it
    /// mapped in the old picture's pixels reaches the Host after the new grid's HELLO_OK. The Host's half: an
    /// in-session rebuild that only rescales the capture keeps the generation, so the Viewer's gate stays open
    /// (`DarkoHostSession.keepsInputGeneration`). Without it in force (a Viewer from before it, Build 9d or an older
    /// iOS build, which would send old-grid coordinates under the kept generation) every rebuild starts a new
    /// generation, as before.
    public static let leaseAcrossRescale = DarkoFeatures(rawValue: 1 << 8)
    /// Everything this build implements (`0x1FF`). The features in force are the intersection of both `EXT_HELLO`s,
    /// so an M2 peer (`0x3F`) keeps the menu bar and the curtain off, and an M3 peer (`0xFF`) the lease across a
    /// rescale. Picture in Picture is the Viewer's own: no bit.
    public static let all: DarkoFeatures = [.fidelity, .audio, .autoUnlock, .overview, .windowAa, .inputLease,
                                            .menuBar, .privacyCurtain, .leaseAcrossRescale]
}

/// `0x01 EXT_HELLO` (both directions): `extVersion u8, features u32, nCodecs u8, codec u8 × n`.
public struct DarkoExtHello: Equatable, Sendable {
    public var extVersion: UInt8
    public var features: DarkoFeatures
    public var codecs: [UInt8]

    public init(extVersion: UInt8 = DarkoWire.extVersion, features: DarkoFeatures = .all,
                codecs: [UInt8] = [DarkoWire.Codec.aacELD]) {
        self.extVersion = extVersion
        self.features = features
        self.codecs = Array(codecs.prefix(Int(UInt8.max)))
    }
}

/// `0x02 FIDELITY_SET` (Viewer → Host): `mode u8, maxVideoKbps u32, maxTileKbps u32, captureScalePct u8,
/// flags u8 (bit0 holdVideo)`. The Compressed parameters travel with every mode (zeros mean automatic).
public struct DarkoFidelitySet: Equatable, Sendable {
    public var mode: FidelityMode
    public var params: CompressedParams

    public init(mode: FidelityMode, params: CompressedParams = .automatic) {
        self.mode = mode
        self.params = params
    }
}

/// What the Viewer asks for in `AUDIO_SET`.
public enum AudioRequestSource: UInt8, Sendable, Codable, CaseIterable {
    case followSharedContent = 0
    case wholeMac = 1
}

/// `0x10 AUDIO_SET` (Viewer → Host): `enabled u8, source u8`.
public struct DarkoAudioSet: Equatable, Sendable {
    public var enabled: Bool
    public var source: AudioRequestSource

    public init(enabled: Bool, source: AudioRequestSource = .followSharedContent) {
        self.enabled = enabled
        self.source = source
    }
}

/// `AUDIO_STATE.status`.
public enum AudioCaptureStatus: UInt8, Sendable, Codable, CaseIterable {
    case off = 0, starting = 1, capturing = 2, failed = 3, locked = 4
}

/// `AUDIO_STATE.source`: what the Host is actually capturing.
public enum AudioCaptureSource: UInt8, Sendable, Codable, CaseIterable {
    case desktop = 0, app = 1, test = 2
}

/// `0x11 AUDIO_STATE` (Host → Viewer): `status u8, source u8, epoch u16, labelLen u8 + label (≤64 B),
/// problemLen u8 + problem (≤160 B)`. Strings are UTF-8; longer ones are cut at a character boundary.
public struct DarkoAudioState: Equatable, Sendable {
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
    case unknown(sub: UInt8, body: [UInt8])

    public var sub: UInt8 {
        switch self {
        case .extHello: DarkoWire.Sub.extHello
        case .fidelitySet: DarkoWire.Sub.fidelitySet
        case .fidelityState: DarkoWire.Sub.fidelityState
        case .audioSet: DarkoWire.Sub.audioSet
        case .audioState: DarkoWire.Sub.audioState
        case .lockState: DarkoWire.Sub.lockState
        case .unlockRequest: DarkoWire.Sub.unlockRequest
        case .unlockResult: DarkoWire.Sub.unlockResult
        case .overviewRequest: DarkoWire.Sub.overviewRequest
        case .overviewState: DarkoWire.Sub.overviewState
        case .overviewCancel: DarkoWire.Sub.overviewCancel
        case .windowAaSet: DarkoWire.Sub.windowAaSet
        case .windowAaState: DarkoWire.Sub.windowAaState
        case .windowAaCaps: DarkoWire.Sub.windowAaCaps
        case .inputLease: DarkoWire.Sub.inputLease
        case .inputStamp: DarkoWire.Sub.inputStamp
        case .inputResync: DarkoWire.Sub.inputResync
        case .inputResyncAck: DarkoWire.Sub.inputResyncAck
        case .inputLeaseAck: DarkoWire.Sub.inputLeaseAck
        case .menuBarRequest: DarkoWire.Sub.menuBarRequest
        case .menuBarTree: DarkoWire.Sub.menuBarTree
        case .menuBarInvoke: DarkoWire.Sub.menuBarInvoke
        case .menuBarResult: DarkoWire.Sub.menuBarResult
        case .curtainSet: DarkoWire.Sub.curtainSet
        case .curtainState: DarkoWire.Sub.curtainState
        case let .unknown(sub, _): sub
        }
    }

    /// The bytes after `sub`, little-endian.
    public func encodePayload() -> [UInt8] {
        var w = DarkoByteWriter()
        switch self {
        case let .extHello(h):
            w.u8(h.extVersion)
            w.u32(h.features.rawValue)
            w.u8(UInt8(h.codecs.count))
            w.bytes(h.codecs)
        case let .fidelitySet(s):
            w.u8(s.mode.rawValue)
            w.u32(s.params.maxVideoKbps)
            w.u32(s.params.maxTileKbps)
            w.u8(s.params.captureScalePct)
            w.u8(s.params.holdVideo ? 1 : 0)
        case let .fidelityState(s):
            w.u8(s.mode.rawValue)
            w.u8(s.status.rawValue)
            w.u8(s.exact ? 1 : 0)
            w.u16(s.captureWidth)
            w.u16(s.captureHeight)
            w.u8((s.rungHalved ? 1 : 0) | (s.videoActive ? 2 : 0))
        case let .audioSet(a):
            w.u8(a.enabled ? 1 : 0)
            w.u8(a.source.rawValue)
        case let .audioState(a):
            w.u8(a.status.rawValue)
            w.u8(a.source.rawValue)
            w.u16(a.epoch)
            w.string(a.label)
            w.string(a.problem)
        case let .lockState(m): m.encode(into: &w)
        case let .unlockRequest(m): m.encode(into: &w)
        case let .unlockResult(m): m.encode(into: &w)
        case let .overviewRequest(m): m.encode(into: &w)
        case let .overviewState(m): m.encode(into: &w)
        case let .overviewCancel(m): m.encode(into: &w)
        case let .windowAaSet(m): m.encode(into: &w)
        case let .windowAaState(m): m.encode(into: &w)
        case let .windowAaCaps(m): m.encode(into: &w)
        case let .inputLease(m): m.encode(into: &w)
        case let .inputStamp(m): m.encode(into: &w)
        case let .inputResync(m): m.encode(into: &w)
        case let .inputResyncAck(m): m.encode(into: &w)
        case let .inputLeaseAck(m): m.encode(into: &w)
        case let .menuBarRequest(m): m.encode(into: &w)
        case let .menuBarTree(m): m.encode(into: &w)
        case let .menuBarInvoke(m): m.encode(into: &w)
        case let .menuBarResult(m): m.encode(into: &w)
        case let .curtainSet(m): m.encode(into: &w)
        case let .curtainState(m): m.encode(into: &w)
        case let .unknown(_, body):
            w.bytes(body)
        }
        return w.bytes
    }

    /// The `DARKO_EXT` TLV body: `sub, payload…`.
    public func encodeBody() -> [UInt8] { [sub] + encodePayload() }

    /// The whole control TLV (type 0xDA, LEB128 length, body).
    public func encodeTLV() -> [UInt8] { DarkoWire.encodeControlTLV(sub: sub, payload: encodePayload()) }

    /// Decodes a TLV body (`sub, payload…`). Nil for an empty body or a malformed payload of a known sub-op;
    /// `.unknown` for a sub-op this build doesn't know.
    public static func decode(body: [UInt8]) -> DarkoExtMessage? {
        guard let sub = body.first else { return nil }
        return decode(sub: sub, payload: body.dropFirst())
    }

    /// Decodes one sub-op's payload. Fields after the ones this build knows are ignored (a newer peer may append
    /// fields); a short payload, an out-of-range enum value or a boolean other than 0/1 is malformed (nil).
    public static func decode(sub: UInt8, payload: ArraySlice<UInt8>) -> DarkoExtMessage? {
        var r = DarkoByteReader(payload)
        switch sub {
        case DarkoWire.Sub.extHello:
            guard let version = r.u8(), let features = r.u32(), let n = r.u8(), let codecs = r.take(Int(n)) else {
                return nil
            }
            return .extHello(DarkoExtHello(extVersion: version, features: DarkoFeatures(rawValue: features),
                                           codecs: Array(codecs)))
        case DarkoWire.Sub.fidelitySet:
            guard let m = r.u8(), let mode = FidelityMode(rawValue: m), let video = r.u32(), let tile = r.u32(),
                  let scale = r.u8(), let flags = r.u8() else { return nil }
            let params = CompressedParams(maxVideoKbps: video, maxTileKbps: tile, captureScalePct: scale,
                                          holdVideo: flags & 1 != 0)
            return .fidelitySet(DarkoFidelitySet(mode: mode, params: params))
        case DarkoWire.Sub.fidelityState:
            guard let m = r.u8(), let mode = FidelityMode(rawValue: m),
                  let s = r.u8(), let status = FidelityStatus(rawValue: s),
                  let exact = r.bool(), let w = r.u16(), let h = r.u16(), let flags = r.u8() else { return nil }
            return .fidelityState(FidelityState(mode: mode, status: status, exact: exact, captureWidth: w,
                                                captureHeight: h, rungHalved: flags & 1 != 0,
                                                videoActive: flags & 2 != 0))
        case DarkoWire.Sub.audioSet:
            guard let enabled = r.bool(), let s = r.u8(), let source = AudioRequestSource(rawValue: s) else {
                return nil
            }
            return .audioSet(DarkoAudioSet(enabled: enabled, source: source))
        case DarkoWire.Sub.audioState:
            guard let st = r.u8(), let status = AudioCaptureStatus(rawValue: st),
                  let so = r.u8(), let source = AudioCaptureSource(rawValue: so), let epoch = r.u16(),
                  let label = r.string(maxBytes: DarkoWire.maxAudioLabelBytes),
                  let problem = r.string(maxBytes: DarkoWire.maxAudioProblemBytes) else { return nil }
            return .audioState(DarkoAudioState(status: status, source: source, epoch: epoch, label: label,
                                               problem: problem))
        case DarkoWire.Sub.lockState: return DarkoLockState.decode(&r).map { .lockState($0) }
        case DarkoWire.Sub.unlockRequest: return DarkoUnlockRequest.decode(&r).map { .unlockRequest($0) }
        case DarkoWire.Sub.unlockResult: return DarkoUnlockResult.decode(&r).map { .unlockResult($0) }
        case DarkoWire.Sub.overviewRequest: return DarkoOverviewRequest.decode(&r).map { .overviewRequest($0) }
        case DarkoWire.Sub.overviewState: return DarkoOverviewState.decode(&r).map { .overviewState($0) }
        case DarkoWire.Sub.overviewCancel: return DarkoOverviewCancel.decode(&r).map { .overviewCancel($0) }
        case DarkoWire.Sub.windowAaSet: return DarkoWindowAaSet.decode(&r).map { .windowAaSet($0) }
        case DarkoWire.Sub.windowAaState: return DarkoWindowAaState.decode(&r).map { .windowAaState($0) }
        case DarkoWire.Sub.windowAaCaps: return DarkoWindowAaCaps.decode(&r).map { .windowAaCaps($0) }
        case DarkoWire.Sub.inputLease: return DarkoInputLease.decode(&r).map { .inputLease($0) }
        case DarkoWire.Sub.inputStamp: return DarkoInputStamp.decode(&r).map { .inputStamp($0) }
        case DarkoWire.Sub.inputResync: return DarkoInputResync.decode(&r).map { .inputResync($0) }
        case DarkoWire.Sub.inputResyncAck: return DarkoInputResyncAck.decode(&r).map { .inputResyncAck($0) }
        case DarkoWire.Sub.inputLeaseAck: return DarkoInputLeaseAck.decode(&r).map { .inputLeaseAck($0) }
        case DarkoWire.Sub.menuBarRequest: return DarkoMenuBarRequest.decode(&r).map { .menuBarRequest($0) }
        case DarkoWire.Sub.menuBarTree: return DarkoMenuBarTree.decode(&r).map { .menuBarTree($0) }
        case DarkoWire.Sub.menuBarInvoke: return DarkoMenuBarInvoke.decode(&r).map { .menuBarInvoke($0) }
        case DarkoWire.Sub.menuBarResult: return DarkoMenuBarResult.decode(&r).map { .menuBarResult($0) }
        case DarkoWire.Sub.curtainSet: return DarkoCurtainSet.decode(&r).map { .curtainSet($0) }
        case DarkoWire.Sub.curtainState: return DarkoCurtainState.decode(&r).map { .curtainState($0) }
        default:
            return .unknown(sub: sub, body: Array(payload))
        }
    }
}

// MARK: - Bytes

/// Little-endian writer (Glass Act's `ByteWriter` convention).
struct DarkoByteWriter {
    private(set) var bytes: [UInt8] = []

    mutating func u8(_ v: UInt8) { bytes.append(v) }
    mutating func u16(_ v: UInt16) {
        bytes.append(UInt8(truncatingIfNeeded: v))
        bytes.append(UInt8(truncatingIfNeeded: v >> 8))
    }
    mutating func u32(_ v: UInt32) {
        for shift in stride(from: 0, to: 32, by: 8) { bytes.append(UInt8(truncatingIfNeeded: v >> UInt32(shift))) }
    }
    mutating func u64(_ v: UInt64) {
        for shift in stride(from: 0, to: 64, by: 8) { bytes.append(UInt8(truncatingIfNeeded: v >> UInt64(shift))) }
    }
    mutating func bytes(_ b: some Sequence<UInt8>) { bytes.append(contentsOf: b) }
    /// `len u8 + UTF-8 bytes`; the caller has already bounded the string.
    mutating func string(_ s: String) {
        let utf8 = Array(s.utf8.prefix(Int(UInt8.max)))
        u8(UInt8(utf8.count))
        bytes(utf8)
    }
    /// LEB128, at most 4 bytes (Glass Act's TLV length).
    mutating func varint(_ v: UInt32) {
        precondition(v < (1 << 28), "varint value exceeds 4-byte LEB128 range")
        var x = v
        repeat {
            var b = UInt8(truncatingIfNeeded: x) & 0x7F
            x >>= 7
            if x != 0 { b |= 0x80 }
            bytes.append(b)
        } while x != 0
    }
}

/// Checked little-endian reader: every read returns nil past the end, so a short payload can never trap.
struct DarkoByteReader {
    private let data: ArraySlice<UInt8>
    private var index: Int

    init(_ data: ArraySlice<UInt8>) {
        self.data = data
        index = data.startIndex
    }

    var isAtEnd: Bool { index >= data.endIndex }

    mutating func u8() -> UInt8? {
        guard index < data.endIndex else { return nil }
        defer { index += 1 }
        return data[index]
    }
    mutating func u16() -> UInt16? {
        guard let b = take(2) else { return nil }
        return UInt16(b[b.startIndex]) | UInt16(b[b.startIndex + 1]) << 8
    }
    mutating func u32() -> UInt32? {
        guard let b = take(4) else { return nil }
        var v: UInt32 = 0
        for (i, byte) in b.enumerated() { v |= UInt32(byte) << UInt32(8 * i) }
        return v
    }
    mutating func u64() -> UInt64? {
        guard let b = take(8) else { return nil }
        var v: UInt64 = 0
        for (i, byte) in b.enumerated() { v |= UInt64(byte) << UInt64(8 * i) }
        return v
    }
    /// A boolean byte: 0 or 1, anything else is malformed.
    mutating func bool() -> Bool? {
        guard let v = u8(), v <= 1 else { return nil }
        return v == 1
    }
    mutating func take(_ n: Int) -> ArraySlice<UInt8>? {
        guard n >= 0, data.endIndex - index >= n else { return nil }
        defer { index += n }
        return data[index ..< index + n]
    }
    /// `len u8 + UTF-8`: nil when longer than `maxBytes`, short, or not valid UTF-8.
    mutating func string(maxBytes: Int) -> String? {
        guard let n = u8(), Int(n) <= maxBytes, let raw = take(Int(n)) else { return nil }
        // `String(validating:)` is macOS 15+; decoding repairs bad sequences, so a changed byte count means invalid.
        let s = String(decoding: raw, as: UTF8.self)
        guard s.utf8.elementsEqual(raw) else { return nil }
        return s
    }
    mutating func varint() -> UInt32? {
        var value: UInt32 = 0
        for i in 0 ..< 4 {
            guard let b = u8() else { return nil }
            value |= UInt32(b & 0x7F) << UInt32(7 * i)
            if b & 0x80 == 0 { return value }
        }
        return nil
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
