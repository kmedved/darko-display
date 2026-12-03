// DarkoEngine — the Host's audio onto the darko stream: DarkoAudio's `AudioPacketSink` over
// `QUICTransport.sendDarkoStream` (engine blueprint §3, "Darko stream").

#if os(macOS)
public import Foundation
public import DarkoAudioWire
public import GlassActTransport
import os

/// What the Host needs of a connection's darko stream: QUICTransport, or a stand-in in tests.
public protocol DarkoStreamTransport: AnyObject, Sendable {
    /// Bytes onto the stream (opened lazily, `0xDA` preamble written once). Any thread.
    func sendDarkoStream(_ data: Data)
    /// What to call when the stream ends mid-session (the next `sendDarkoStream` reopens it). Set on the
    /// transport's own queue, where it fires, so it is safe once the transport runs. Any thread.
    func setOnDarkoStreamReset(_ handler: @escaping @Sendable () -> Void)
}

extension QUICTransport: DarkoStreamTransport {}

/// The Host's `AudioPacketSink`: each whole TLV the audio pipeline frames (`AUDIO_FORMAT`, `AUDIO_PACKETS`, by
/// `AudioStreamFraming`) goes onto the darko stream as it is, in order.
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
    }

    private struct State {
        var latestFormatFrame: Data?
        var latestFormat: AudioFormatMessage?
        var needsFormat = false
        var closed = false
        var counters = Counters()
    }

    private let transmit: @Sendable (Data) -> Void
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    /// `send`: where the bytes go (the darko stream). For tests, a closure that keeps them.
    public init(send: @escaping @Sendable (Data) -> Void) {
        transmit = send
    }

    /// Onto `stream`'s darko stream (held weakly: the connection owns the transport).
    public convenience init(stream: any DarkoStreamTransport) {
        self.init { [weak stream] data in stream?.sendDarkoStream(data) }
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
        s.counters.messagesSent += 1
        s.counters.bytesSent += bytes.count
        transmit(bytes)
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
