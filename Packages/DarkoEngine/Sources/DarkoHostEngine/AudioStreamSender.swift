// DarkoEngine — the Host's audio onto the darko stream: DarkoAudio's `AudioPacketSink` over
// `QUICTransport.sendDarkoStream`.

#if os(macOS)
import Foundation
import DarkoAudioWire
import GlassActTransport
import os

/// What the Host needs of a connection's two darko lanes: QUICTransport, or a stand-in in tests.
///
/// - The darko stream (`0xDA`, control priority): audio only. `AUDIO_FORMAT` goes reliably (`sendDarkoStream(_:)`),
///   `AUDIO_PACKETS` through the backlog cap (`sendDarkoStream(_:maxUnsentBytes:)`), so a stalled wireless link sheds
///   fresh packets instead of queueing seconds of stale sound ahead of everything else.
/// - The bulk stream (`0xDB`, bulk priority): `OVERVIEW_THUMB` chunks and large `MENU_TREE`s (`DarkoStreamBulkPacer`).
protocol DarkoStreamTransport: AnyObject, Sendable {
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

/// The Host's `AudioPacketSink`: each whole TLV the audio pipeline frames (`AUDIO_FORMAT`, `AUDIO_PACKETS`) goes
/// onto the darko stream as it is, in order. `AUDIO_FORMAT` always goes (the decoder can't start without it);
/// `AUDIO_PACKETS` is dropped whole while the stream's backlog is past the cap
/// (`QUICTransport.defaultDarkoAudioMaxUnsentBytes`, about a second of sound): the Viewer conceals a gap, which is
/// better than sound heard seconds behind the picture.
///
/// After the stream is reopened (`streamDidReset`) the Viewer's deframer starts empty, so the latest
/// `AUDIO_FORMAT` is sent again ahead of the next packets.
///
/// Threads: `send` is called on the audio pipeline's queue; the rest from any thread. Sends happen under the
/// sender's lock, so a resend never lands between two messages out of order.
final class AudioStreamSender: AudioPacketSink, Sendable {
    private struct State {
        var latestFormat: Data?
        var needsFormat = false
        var closed = false
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    /// Held weakly: the connection owns the transport.
    private weak let stream: (any DarkoStreamTransport)?

    init(stream: any DarkoStreamTransport) {
        self.stream = stream
    }

    /// One whole TLV (`type u8 | len varint | body`), from the pipeline's queue.
    func send(_ bytes: Data) {
        state.withLock { s in
            guard !s.closed, let stream else { return }
            if bytes.first == AudioStreamMessage.typeFormat {
                s.latestFormat = bytes
                s.needsFormat = false
                stream.sendDarkoStream(bytes)
                return
            }
            if s.needsFormat, let format = s.latestFormat {
                s.needsFormat = false
                stream.sendDarkoStream(format)
            }
            stream.sendDarkoStream(bytes, maxUnsentBytes: QUICTransport.defaultDarkoAudioMaxUnsentBytes)
        }
    }

    /// The darko stream was reset (QUICTransport `onDarkoStreamReset`): the latest format goes again ahead of the
    /// next packets. Any thread.
    func streamDidReset() {
        state.withLock { $0.needsFormat = true }
    }

    /// The session ended: nothing more is sent. Any thread.
    func close() {
        state.withLock { $0.closed = true }
    }
}
#endif
