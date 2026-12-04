// darko-display's M2 productivity sub-ops (extras blueprint §1.2): Mac Auto-Unlock (0x20–0x22), the All Screens
// overview (0x30–0x32) and per-window Aa (0x40–0x42). Fixed-size little-endian layouts, written and read with
// `DarkoByteWriter` / `DarkoByteReader`; `DarkoExtMessage` (DarkoWire.swift) dispatches to them. As for the M1
// sub-ops, bytes after the known fields are ignored, and a short payload, an out-of-range enum value or a boolean
// other than 0/1 is malformed.
import Foundation

// MARK: - 0x20 LOCK_STATE

/// `LOCK_STATE.state`.
public enum LockScreenState: UInt8, Sendable, Codable, CaseIterable {
    case unlocked = 0
    case locked = 1
    /// Locked, and the lock screen's password field signal has held for the settle time.
    case lockedReady = 2
    /// Another user has the screen (fast user switching): the Host never types.
    case offConsole = 3

    /// This user's session is locked (ready or not).
    public var isLocked: Bool { self == .locked || self == .lockedReady }
}

/// `LOCK_STATE.reason`: why `canUnlock` is false.
public enum UnlockUnavailableReason: UInt8, Sendable, Codable, CaseIterable {
    case none = 0
    case disabledOnHost = 1
    case noAccessibility = 2
    case viewOnly = 3
    case agent = 4
    case rateLimited = 5
    case offConsole = 6
}

/// `0x20 LOCK_STATE` (Host → Viewer): `epoch u16 · state u8 · canUnlock u8 (bool) · reason u8 · retryAfterSec u16`,
/// 7 bytes. `epoch` counts locks, so a Viewer sends at most one `UNLOCK_REQUEST` per lock.
public struct DarkoLockState: Equatable, Sendable {
    public static let payloadLength = 7

    public var epoch: UInt16
    public var state: LockScreenState
    public var canUnlock: Bool
    public var reason: UnlockUnavailableReason
    public var retryAfterSec: UInt16

    public init(epoch: UInt16, state: LockScreenState, canUnlock: Bool, reason: UnlockUnavailableReason = .none,
                retryAfterSec: UInt16 = 0) {
        self.epoch = epoch
        self.state = state
        self.canUnlock = canUnlock
        self.reason = reason
        self.retryAfterSec = retryAfterSec
    }

    func encode(into w: inout DarkoByteWriter) {
        w.u16(epoch)
        w.u8(state.rawValue)
        w.u8(canUnlock ? 1 : 0)
        w.u8(reason.rawValue)
        w.u16(retryAfterSec)
    }

    static func decode(_ r: inout DarkoByteReader) -> DarkoLockState? {
        guard let epoch = r.u16(), let s = r.u8(), let state = LockScreenState(rawValue: s), let can = r.bool(),
              let re = r.u8(), let reason = UnlockUnavailableReason(rawValue: re), let retry = r.u16() else {
            return nil
        }
        return DarkoLockState(epoch: epoch, state: state, canUnlock: can, reason: reason, retryAfterSec: retry)
    }
}

// MARK: - 0x21 UNLOCK_REQUEST

/// `0x21 UNLOCK_REQUEST` (Viewer → Host): `requestID u16 · epoch u16 · pwLen u16 (1…256) · pw[256]`, the password's
/// UTF-8 padded with zeros: always 262 payload bytes (263 with the sub byte), so neither the wire nor Glass Act's TLV
/// logging shows the password's length.
///
/// Every printed form (`String(describing:)`, `debugDescription`, `dump`, and the enclosing `DarkoExtMessage`) is
/// `<redacted>`. Call `zeroize()` as soon as the request is sent or typed; Swift cannot reach copies made before that
/// (copy-on-write), so this is best effort, as the blueprint says.
public struct DarkoUnlockRequest: Equatable, Sendable {
    public static let maxPasswordBytes = 256
    /// requestID + epoch + pwLen + the padded field.
    public static let payloadLength = 6 + maxPasswordBytes

    public var requestID: UInt16
    public var epoch: UInt16
    /// The password's UTF-8 bytes (1…256 of them; empty after `zeroize()`).
    public private(set) var password: [UInt8]

    /// Nil unless the password is 1…256 bytes. Typability (`UnlockPasswordRules.isTypable`) is checked separately:
    /// the Host answers `invalidPassword`, so the codec itself carries any bytes.
    public init?(requestID: UInt16, epoch: UInt16, password: [UInt8]) {
        guard (1 ... Self.maxPasswordBytes).contains(password.count) else { return nil }
        self.requestID = requestID
        self.epoch = epoch
        self.password = password
    }

    /// Overwrites the password with zeros and empties it. A zeroized request encodes as malformed (`pwLen` 0).
    public mutating func zeroize() {
        DarkoSecret.wipe(&password)
    }

    func encode(into w: inout DarkoByteWriter) {
        let n = min(password.count, Self.maxPasswordBytes)
        w.u16(requestID)
        w.u16(epoch)
        w.u16(UInt16(n))
        w.bytes(password.prefix(n))
        w.bytes(repeatElement(0, count: Self.maxPasswordBytes - n))
    }

    static func decode(_ r: inout DarkoByteReader) -> DarkoUnlockRequest? {
        guard let id = r.u16(), let epoch = r.u16(), let len = r.u16(),
              (1 ... UInt16(maxPasswordBytes)).contains(len), let field = r.take(maxPasswordBytes),
              field.dropFirst(Int(len)).allSatisfy({ $0 == 0 }) else { return nil }
        return DarkoUnlockRequest(requestID: id, epoch: epoch, password: Array(field.prefix(Int(len))))
    }
}

extension DarkoUnlockRequest: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "<redacted>" }
    public var debugDescription: String { "<redacted>" }
    /// No children, so `dump` and `Mirror` walk nothing (not even the length).
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}

/// Which passwords can be typed into the lock screen: valid UTF-8, 1…256 bytes, and no character that could submit
/// the field early or mean something other than text: no C0 control (tab, newline, return…), no DEL, no C1 control
/// (U+0080–U+009F, NEL among them), no U+2028 / U+2029. Both sides check; the Host answers `invalidPassword`.
public enum UnlockPasswordRules {
    public static let maxBytes = DarkoUnlockRequest.maxPasswordBytes

    public static func isTypable(_ bytes: some Collection<UInt8>) -> Bool {
        guard (1 ... maxBytes).contains(bytes.count) else { return false }
        var input = bytes.makeIterator()
        var decoder = Unicode.UTF8()
        while true {
            switch decoder.decode(&input) {
            case let .scalarValue(scalar):
                guard isAllowed(scalar) else { return false }
            case .emptyInput:
                return true
            case .error:
                return false
            }
        }
    }

    public static func isTypable(_ password: String) -> Bool { isTypable(password.utf8) }

    static func isAllowed(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x00 ... 0x1F, 0x7F ... 0x9F, 0x2028, 0x2029: false
        default: true
        }
    }
}

// MARK: - 0x22 UNLOCK_RESULT

/// `UNLOCK_RESULT.result`.
public enum UnlockResultCode: UInt8, Sendable, Codable, CaseIterable {
    case unlocked = 0
    /// Typed once, still locked after the Host's check (12 s since Fable review §2; 6 s before). The only code that
    /// counts as a miss.
    case wrongPassword = 1
    case rateLimited = 2
    case notLocked = 3
    case unavailable = 4
    /// The password field never became ready within the Host's 10 s.
    case notReady = 5
    case busy = 6
    case staleEpoch = 7
    /// Interim: typed, and the Host is checking.
    case typed = 8
    /// Not typable (`UnlockPasswordRules`).
    case invalidPassword = 9

    /// Counts toward `AutoUnlockFailures.stopAfter` and the Host's rate limits. Nothing else does: every other code
    /// either typed nothing or (for `typed`) has not been judged yet.
    public var countsAsMiss: Bool { self == .wrongPassword }
    /// The Host typed something for this request.
    public var somethingWasTyped: Bool { self == .unlocked || self == .wrongPassword || self == .typed }
    /// More is coming for this request (`typed` is followed by `unlocked` or `wrongPassword`).
    public var isInterim: Bool { self == .typed }
}

/// `0x22 UNLOCK_RESULT` (Host → Viewer): `requestID u16 · epoch u16 · result u8 · retryAfterSec u16`, 7 bytes.
public struct DarkoUnlockResult: Equatable, Sendable {
    public static let payloadLength = 7

    public var requestID: UInt16
    public var epoch: UInt16
    public var result: UnlockResultCode
    public var retryAfterSec: UInt16

    public init(requestID: UInt16, epoch: UInt16, result: UnlockResultCode, retryAfterSec: UInt16 = 0) {
        self.requestID = requestID
        self.epoch = epoch
        self.result = result
        self.retryAfterSec = retryAfterSec
    }

    func encode(into w: inout DarkoByteWriter) {
        w.u16(requestID)
        w.u16(epoch)
        w.u8(result.rawValue)
        w.u16(retryAfterSec)
    }

    static func decode(_ r: inout DarkoByteReader) -> DarkoUnlockResult? {
        guard let id = r.u16(), let epoch = r.u16(), let c = r.u8(), let code = UnlockResultCode(rawValue: c),
              let retry = r.u16() else { return nil }
        return DarkoUnlockResult(requestID: id, epoch: epoch, result: code, retryAfterSec: retry)
    }
}

// MARK: - 0x30 OVERVIEW_REQUEST

/// The still-image format of an overview snapshot.
public enum OverviewImageFormat: UInt8, Sendable, Codable, CaseIterable {
    case jpeg = 1
    case heic = 2
}

/// `0x30 OVERVIEW_REQUEST` (Viewer → Host): `seq u16 · displayID u32 (0 = all) · maxSide u16 (64…960) ·
/// quality u8 (1…100) · format u8 (1 jpeg, 2 heic)`, 10 bytes. The initializer clamps; the decoder refuses values out
/// of range.
public struct DarkoOverviewRequest: Equatable, Sendable {
    public static let payloadLength = 10
    public static let allDisplays: UInt32 = 0
    public static let maxSideRange: ClosedRange<UInt16> = 64 ... 960
    public static let qualityRange: ClosedRange<UInt8> = 1 ... 100
    public static let defaultMaxSide: UInt16 = 480
    public static let defaultQuality: UInt8 = 50

    public var seq: UInt16
    public var displayID: UInt32
    public private(set) var maxSide: UInt16
    public private(set) var quality: UInt8
    public var format: OverviewImageFormat

    public init(seq: UInt16, displayID: UInt32 = DarkoOverviewRequest.allDisplays,
                maxSide: UInt16 = DarkoOverviewRequest.defaultMaxSide,
                quality: UInt8 = DarkoOverviewRequest.defaultQuality, format: OverviewImageFormat = .jpeg) {
        self.seq = seq
        self.displayID = displayID
        self.maxSide = maxSide.clamped(to: Self.maxSideRange)
        self.quality = quality.clamped(to: Self.qualityRange)
        self.format = format
    }

    func encode(into w: inout DarkoByteWriter) {
        w.u16(seq)
        w.u32(displayID)
        w.u16(maxSide)
        w.u8(quality)
        w.u8(format.rawValue)
    }

    static func decode(_ r: inout DarkoByteReader) -> DarkoOverviewRequest? {
        guard let seq = r.u16(), let id = r.u32(), let side = r.u16(), maxSideRange.contains(side),
              let q = r.u8(), qualityRange.contains(q), let f = r.u8(),
              let format = OverviewImageFormat(rawValue: f) else { return nil }
        return DarkoOverviewRequest(seq: seq, displayID: id, maxSide: side, quality: q, format: format)
    }
}

// MARK: - 0x31 OVERVIEW_STATE

/// `OVERVIEW_STATE.status`.
public enum OverviewStatus: UInt8, Sendable, Codable, CaseIterable {
    /// Chunks follow on the bulk stream (`0xDB`, `OVERVIEW_THUMB`).
    case sending = 0
    case locked = 1
    case notOffered = 2
    case busy = 3
    case failed = 4
    case noScreenRecording = 5
    case tooLarge = 6
}

/// `0x31 OVERVIEW_STATE` (Host → Viewer): `seq u16 · displayID u32 · status u8 · totalBytes u32`, 11 bytes.
public struct DarkoOverviewState: Equatable, Sendable {
    public static let payloadLength = 11

    public var seq: UInt16
    public var displayID: UInt32
    public var status: OverviewStatus
    public var totalBytes: UInt32

    public init(seq: UInt16, displayID: UInt32, status: OverviewStatus, totalBytes: UInt32 = 0) {
        self.seq = seq
        self.displayID = displayID
        self.status = status
        self.totalBytes = totalBytes
    }

    func encode(into w: inout DarkoByteWriter) {
        w.u16(seq)
        w.u32(displayID)
        w.u8(status.rawValue)
        w.u32(totalBytes)
    }

    static func decode(_ r: inout DarkoByteReader) -> DarkoOverviewState? {
        guard let seq = r.u16(), let id = r.u32(), let s = r.u8(), let status = OverviewStatus(rawValue: s),
              let total = r.u32() else { return nil }
        return DarkoOverviewState(seq: seq, displayID: id, status: status, totalBytes: total)
    }
}

// MARK: - 0x32 OVERVIEW_CANCEL

/// `0x32 OVERVIEW_CANCEL` (Viewer → Host): `seq u16` (0 = every request), 2 bytes.
public struct DarkoOverviewCancel: Equatable, Sendable {
    public static let payloadLength = 2
    public static let all: UInt16 = 0

    public var seq: UInt16

    public init(seq: UInt16 = DarkoOverviewCancel.all) { self.seq = seq }

    public var cancelsAll: Bool { seq == Self.all }

    func encode(into w: inout DarkoByteWriter) { w.u16(seq) }

    static func decode(_ r: inout DarkoByteReader) -> DarkoOverviewCancel? {
        r.u16().map { DarkoOverviewCancel(seq: $0) }
    }
}

// MARK: - 0x40 WINDOW_AA_SET

/// `0x40 WINDOW_AA_SET` (Viewer → Host): `seq u16 · windowID u32 · enabled u8 · aaX100 u16 ∈ {50,75,100,125,150} ·
/// paneW u16 · paneH u16` (device points), 13 bytes. `enabled = 0` is Aa Off (the window goes back to its own size).
public struct DarkoWindowAaSet: Equatable, Sendable {
    public static let payloadLength = 13
    /// `AaScale.detents` × 100.
    public static let allowedAaX100: [UInt16] = [50, 75, 100, 125, 150]

    public var seq: UInt16
    public var windowID: UInt32
    public var enabled: Bool
    /// Always one of `allowedAaX100` (the initializer snaps to the nearest).
    public private(set) var aaX100: UInt16
    public var paneWidth: UInt16
    public var paneHeight: UInt16

    public init(seq: UInt16, windowID: UInt32, enabled: Bool, aaX100: UInt16, paneWidth: UInt16,
                paneHeight: UInt16) {
        self.seq = seq
        self.windowID = windowID
        self.enabled = enabled
        self.aaX100 = Self.snapped(aaX100)
        self.paneWidth = paneWidth
        self.paneHeight = paneHeight
    }

    /// From an Aa value (`AaScale`), snapped to its detent.
    public init(seq: UInt16, windowID: UInt32, enabled: Bool, aa: Double, paneWidth: UInt16, paneHeight: UInt16) {
        self.init(seq: seq, windowID: windowID, enabled: enabled, aaX100: UInt16((AaScale.snapped(aa) * 100).rounded()),
                  paneWidth: paneWidth, paneHeight: paneHeight)
    }

    /// Device points per Mac point.
    public var aa: Double { Double(aaX100) / 100 }

    static func snapped(_ v: UInt16) -> UInt16 {
        allowedAaX100.min(by: { abs(Int($0) - Int(v)) < abs(Int($1) - Int(v)) }) ?? 100
    }

    func encode(into w: inout DarkoByteWriter) {
        w.u16(seq)
        w.u32(windowID)
        w.u8(enabled ? 1 : 0)
        w.u16(aaX100)
        w.u16(paneWidth)
        w.u16(paneHeight)
    }

    static func decode(_ r: inout DarkoByteReader) -> DarkoWindowAaSet? {
        guard let seq = r.u16(), let id = r.u32(), let enabled = r.bool(), let aa = r.u16(),
              allowedAaX100.contains(aa), let w = r.u16(), let h = r.u16() else { return nil }
        return DarkoWindowAaSet(seq: seq, windowID: id, enabled: enabled, aaX100: aa, paneWidth: w, paneHeight: h)
    }
}

// MARK: - 0x41 WINDOW_AA_STATE

/// `WINDOW_AA_STATE.status`.
public enum WindowAaStatus: UInt8, Sendable, Codable, CaseIterable {
    /// Off, or restored to the window's own size.
    case off = 0
    case applied = 1
    /// The window can't be resized.
    case refused = 2
    case fullScreen = 3
    case noAccessibility = 4
    case notShared = 5
    case locked = 6
    case timedOut = 7
    case pending = 8
}

/// `WINDOW_AA_STATE.flags`. Unknown bits are ignored on decode.
public struct WindowAaFlags: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    /// The app enforced a minimum size: the window is larger than asked.
    public static let minClamped = WindowAaFlags(rawValue: 1 << 0)
    /// Stopped at the visible area (or the stage) before reaching the size asked.
    public static let maxClamped = WindowAaFlags(rawValue: 1 << 1)
    /// On the stage display.
    public static let staged = WindowAaFlags(rawValue: 1 << 2)
    /// A restore failed (the screen was locked, say) and will be retried.
    public static let restorePending = WindowAaFlags(rawValue: 1 << 3)
    public static let known: WindowAaFlags = [.minClamped, .maxClamped, .staged, .restorePending]
}

/// `0x41 WINDOW_AA_STATE` (Host → Viewer): `seq u16 · windowID u32 · status u8 · flags u8 · appliedAaX100 u16 ·
/// actualW u16 · actualH u16`, 14 bytes. `appliedAaX100` is the scale actually in effect, `round(100·paneW/actualW)`,
/// so a window stopped at its minimum size reports its real scale (any value, not just a detent).
public struct DarkoWindowAaState: Equatable, Sendable {
    public static let payloadLength = 14

    public var seq: UInt16
    public var windowID: UInt32
    public var status: WindowAaStatus
    public var flags: WindowAaFlags
    public var appliedAaX100: UInt16
    public var actualWidth: UInt16
    public var actualHeight: UInt16

    public init(seq: UInt16, windowID: UInt32, status: WindowAaStatus, flags: WindowAaFlags = [],
                appliedAaX100: UInt16, actualWidth: UInt16, actualHeight: UInt16) {
        self.seq = seq
        self.windowID = windowID
        self.status = status
        self.flags = flags.intersection(.known)
        self.appliedAaX100 = appliedAaX100
        self.actualWidth = actualWidth
        self.actualHeight = actualHeight
    }

    /// `round(100 · paneWidth ÷ actualWidth)`, 0 when the width is unknown, at most `UInt16.max`.
    public static func appliedAaX100(paneWidth: UInt16, actualWidth: UInt16) -> UInt16 {
        guard actualWidth > 0 else { return 0 }
        return UInt16(min(Double(UInt16.max), (100 * Double(paneWidth) / Double(actualWidth)).rounded()))
    }

    func encode(into w: inout DarkoByteWriter) {
        w.u16(seq)
        w.u32(windowID)
        w.u8(status.rawValue)
        w.u8(flags.rawValue)
        w.u16(appliedAaX100)
        w.u16(actualWidth)
        w.u16(actualHeight)
    }

    static func decode(_ r: inout DarkoByteReader) -> DarkoWindowAaState? {
        guard let seq = r.u16(), let id = r.u32(), let s = r.u8(), let status = WindowAaStatus(rawValue: s),
              let f = r.u8(), let applied = r.u16(), let w = r.u16(), let h = r.u16() else { return nil }
        return DarkoWindowAaState(seq: seq, windowID: id, status: status, flags: WindowAaFlags(rawValue: f),
                                  appliedAaX100: applied, actualWidth: w, actualHeight: h)
    }
}

// MARK: - 0x42 WINDOW_AA_CAPS

/// `WINDOW_AA_CAPS.flags`. Unknown bits are ignored on decode.
public struct WindowAaCapsFlags: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    /// The Host has Accessibility (it can resize windows at all).
    public static let accessibility = WindowAaCapsFlags(rawValue: 1 << 0)
    /// The Host could make a stage display.
    public static let stageAvailable = WindowAaCapsFlags(rawValue: 1 << 1)
    /// A stage display is in use (`stageDisplayID`).
    public static let stageEnabled = WindowAaCapsFlags(rawValue: 1 << 2)
    public static let known: WindowAaCapsFlags = [.accessibility, .stageAvailable, .stageEnabled]
}

/// `0x42 WINDOW_AA_CAPS` (Host → Viewer): `flags u8 · stageDisplayID u32`, 5 bytes. The Viewer hides the stage
/// display from All Screens.
public struct DarkoWindowAaCaps: Equatable, Sendable {
    public static let payloadLength = 5

    public var flags: WindowAaCapsFlags
    /// 0 when there is no stage display.
    public var stageDisplayID: UInt32

    public init(flags: WindowAaCapsFlags, stageDisplayID: UInt32 = 0) {
        self.flags = flags.intersection(.known)
        self.stageDisplayID = stageDisplayID
    }

    func encode(into w: inout DarkoByteWriter) {
        w.u8(flags.rawValue)
        w.u32(stageDisplayID)
    }

    static func decode(_ r: inout DarkoByteReader) -> DarkoWindowAaCaps? {
        guard let f = r.u8(), let stage = r.u32() else { return nil }
        return DarkoWindowAaCaps(flags: WindowAaCapsFlags(rawValue: f), stageDisplayID: stage)
    }
}

// MARK: - Secrets

/// Best-effort wiping of secret buffers (`memset_s`, which the optimizer may not remove). Copies made before the
/// wipe (copy-on-write) are out of reach.
public enum DarkoSecret {
    /// Zeros every byte, then empties the array.
    public static func wipe(_ bytes: inout [UInt8]) {
        bytes.withUnsafeMutableBytes { raw in
            if let base = raw.baseAddress { _ = memset_s(base, raw.count, 0, raw.count) }
        }
        bytes.removeAll()
    }

    /// Zeros every byte, then empties the data.
    public static func wipe(_ data: inout Data) {
        data.withUnsafeMutableBytes { raw in
            if let base = raw.baseAddress { _ = memset_s(base, raw.count, 0, raw.count) }
        }
        data.removeAll()
    }
}

private extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self { min(range.upperBound, max(range.lowerBound, self)) }
}
