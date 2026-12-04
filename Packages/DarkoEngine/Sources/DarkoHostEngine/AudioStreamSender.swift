// DarkoEngine — the Host's audio onto the darko stream: DarkoAudio's `AudioPacketSink` over
// `QUICTransport.sendDarkoStream` (engine blueprint §3, "Darko stream").

#if os(macOS)
public import Foundation
public import DarkoAudioWire
public import GlassActTransport
import os

/// What the Host needs of a connection's two darko lanes: QUICTransport, or a stand-in in tests.
///
/// - The darko stream (`0xDA`, control priority): audio only. `AUDIO_FORMAT` goes reliably (`sendDarkoStream(_:)`),
///   `AUDIO_PACKETS` through the backlog cap (`sendDarkoStream(_:maxUnsentBytes:)`), so a stalled wireless link sheds
///   fresh packets instead of queueing seconds of stale sound ahead of everything else.
/// - The bulk stream (`0xDB`, bulk priority): `OVERVIEW_THUMB` chunks only (`DarkoStreamBulkPacer`), never on `0xDA`.
public protocol DarkoStreamTransport: AnyObject, Sendable {
    /// Bytes onto the darko stream (opened lazily, `0xDA` preamble written once). Any thread.
    func sendDarkoStream(_ data: Data)
    /// `data` onto the darko stream unless its backlog is already past `maxUnsentBytes`: then it is dropped whole
    /// and the result is false. `data` must be whole messages. Any thread.
    @discardableResult
    func sendDarkoStream(_ data: Data, maxUnsentBytes: Int) -> Bool
    /// What to call when the stream ends mid-session (the next `sendDarkoStream` reopens it). Set on the
    /// transport's own queue, where it fires, so it is safe once the transport runs. Any thread.
    func setOnDarkoStreamReset(_ handler: @escaping @Sendable () -> Void)
    /// Bytes onto the bulk stream (opened lazily at bulk priority, `0xDB` preamble written once). Any thread.
    func sendDarkoBulkStream(_ data: Data)
    /// As `setOnDarkoStreamReset`, for the bulk stream.
    func setOnDarkoBulkStreamReset(_ handler: @escaping @Sendable () -> Void)
    /// What the connection's packet path is now (a relayed path gets the conservative ceilings). Any thread.
    var pathInfo: PacketPathInfo { get }
}

extension QUICTransport: DarkoStreamTransport {}

/// The Host's `AudioPacketSink`: each whole TLV the audio pipeline frames (`AUDIO_FORMAT`, `AUDIO_PACKETS`, by
/// `AudioStreamFraming`) goes onto the darko stream as it is, in order. `AUDIO_FORMAT` always goes (the decoder
/// can't start without it); `AUDIO_PACKETS` is dropped whole while the stream's backlog is past the cap
/// (`QUICTransport.defaultDarkoAudioMaxUnsentBytes`, about a second of sound): the Viewer conceals a gap, which is
/// better than sound heard seconds behind the picture (Carbon B.3).
///
/// After the stream is reopened (`streamDidReset`) the Viewer's deframer starts empty, so the latest
/// `AUDIO_FORMAT` is sent again ahead of the next packets (blueprint §3: "after a reopen, re-send the current
/// AUDIO_FORMAT first"); `resendLatestFormat()` does it at once.
///
/// Threads: `send` is called on the audio pipeline's queue; the rest from any thread. Sends happen under the
/// sender's lock, so a resend never lands between two messages out of order.
public final class AudioStreamSender: AudioPacketSink, @unchecked Sendable {   // all state under `state`
    public struct Counters: Equatable, Sendable {
        /// TLVs handed to the stream (resends included).
        public var messagesSent = 0
        public var bytesSent = 0
        /// `AUDIO_FORMAT`s the pipeline sent.
        public var formatsSent = 0
        /// `AUDIO_FORMAT`s sent again after a reopen (or on request).
        public var formatResends = 0
        /// Stream resets reported.
        public var streamResets = 0
        /// Sends dropped after `close()`.
        public var droppedAfterClose = 0
        /// `AUDIO_PACKETS` dropped because the stream's backlog was past the cap (a stalled link).
        public var packetsDroppedForBacklog = 0
    }

    private struct State {
        var latestFormatFrame: Data?
        var latestFormat: AudioFormatMessage?
        var needsFormat = false
        var closed = false
        var counters = Counters()
    }

    /// Where a TLV goes: `droppable` for `AUDIO_PACKETS` (true: it went; false: shed for the backlog).
    private let transmit: @Sendable (_ data: Data, _ droppable: Bool) -> Bool
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    /// `send`: where the bytes go (the darko stream), every message whole and never shed. For tests, a closure that
    /// keeps them.
    public init(send: @escaping @Sendable (Data) -> Void) {
        transmit = { data, _ in
            send(data)
            return true
        }
    }

    /// `send`: where a message goes. `droppable` is true for `AUDIO_PACKETS`, which the closure may shed (returning
    /// false); `AUDIO_FORMAT` must always go.
    public init(transmit: @escaping @Sendable (_ data: Data, _ droppable: Bool) -> Bool) {
        self.transmit = transmit
    }

    /// Onto `stream`'s darko stream (held weakly: the connection owns the transport): `AUDIO_FORMAT` reliably,
    /// `AUDIO_PACKETS` shed while the stream's backlog is past `maxUnsentBytes`.
    public convenience init(stream: any DarkoStreamTransport,
                            maxUnsentBytes: Int = QUICTransport.defaultDarkoAudioMaxUnsentBytes) {
        self.init(transmit: { [weak stream] data, droppable in
            guard let stream else { return false }
            if droppable { return stream.sendDarkoStream(data, maxUnsentBytes: maxUnsentBytes) }
            stream.sendDarkoStream(data)
            return true
        })
    }

    // MARK: AudioPacketSink

    /// One whole TLV (`type u8 | len varint | body`), from the pipeline's queue.
    public func send(_ bytes: Data) {
        guard let type = bytes.first else { return }
        state.withLockUnchecked { s in
            guard !s.closed else {
                s.counters.droppedAfterClose += 1
                return
            }
            if type == AudioStreamMessage.typeFormat {
                s.latestFormatFrame = bytes
                s.latestFormat = Self.parseFormat(bytes)
                s.needsFormat = false
                s.counters.formatsSent += 1
            } else if s.needsFormat, let format = s.latestFormatFrame {
                s.needsFormat = false
                s.counters.formatResends += 1
                emit(format, &s)
            }
            emit(bytes, &s)
        }
    }

    private func emit(_ bytes: Data, _ s: inout State) {
        let droppable = bytes.first != AudioStreamMessage.typeFormat
        guard transmit(bytes, droppable) else {
            s.counters.packetsDroppedForBacklog += 1
            return
        }
        s.counters.messagesSent += 1
        s.counters.bytesSent += bytes.count
    }

    // MARK: The stream

    /// The darko stream was reset (QUICTransport `onDarkoStreamReset`): the latest format goes again ahead of the
    /// next packets. Any thread.
    public func streamDidReset() {
        state.withLockUnchecked { s in
            s.counters.streamResets += 1
            s.needsFormat = s.latestFormatFrame != nil
        }
    }

    /// Sends the latest `AUDIO_FORMAT` now, if there is one (call it on the pipeline's queue to keep it ahead of the
    /// packets that follow). Returns whether one was sent.
    @discardableResult
    public func resendLatestFormat() -> Bool {
        state.withLockUnchecked { s in
            guard !s.closed, let format = s.latestFormatFrame else { return false }
            s.needsFormat = false
            s.counters.formatResends += 1
            emit(format, &s)
            return true
        }
    }

    /// The session ended: nothing more is sent. Any thread.
    public func close() {
        state.withLockUnchecked { $0.closed = true }
    }

    /// The format last sent (nil before the first).
    public var latestFormat: AudioFormatMessage? { state.withLockUnchecked { $0.latestFormat } }
    public var counters: Counters { state.withLockUnchecked { $0.counters } }
    public var isClosed: Bool { state.withLockUnchecked { $0.closed } }

    private static func parseFormat(_ frame: Data) -> AudioFormatMessage? {
        var deframer = AudioStreamDeframer()
        deframer.append(frame)
        if case .message(.format(let f)) = deframer.next() { return f }
        return nil
    }
}
#endif
