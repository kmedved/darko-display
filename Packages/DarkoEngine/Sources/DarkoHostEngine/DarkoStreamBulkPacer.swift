// DarkoEngine — All Screens thumbnails onto the bulk stream, paced, and the menu trees too large to go inline, at once.
// Derived in approach from Duo Desktop's `sendDisplaySnapshots` pacing (MIT, Copyright (c) 2026 Ben Thompson); no
// Duo code copied.

#if os(macOS)
import Foundation
import DarkoCore

/// Sends `OVERVIEW_THUMB` chunks one at a time, one per `interval`, onto the bulk stream (`0xDB`, bulk priority:
/// `QUICTransport.sendDarkoBulkStream`), and never onto the darko stream (`0xDA`), whose audio they would delay.
/// 8 KiB chunks every 25 ms is at most about 2.6 Mbit/s, and the transport queues them behind control and audio.
///
/// Thumbnails go first in, first out; each is whole or not at all from the Viewer's side. A newer snapshot of a screen
/// replaces, in place, one still waiting to start, so what is held is at most one being sent and one waiting per screen
/// however fast a peer asks.
///
/// Thread-safe: every call from any thread. The state is confined to the pacer's own serial queue. The timer runs only
/// while something is queued.
final class DarkoStreamBulkPacer: @unchecked Sendable {   // `pending` and `timer` confined to `queue`
    static let defaultInterval: Double = 0.025

    private struct Thumbnail {
        var seq: UInt16
        var displayID: UInt32
        var tlvs: [Data]
        /// The next of `tlvs` to send; 0: not started.
        var next = 0
    }

    private let interval: Double
    private let queue = DispatchQueue(label: "darko.host.bulk-pacer", qos: .utility)
    private let transmit: @Sendable (Data) -> Void
    private let onAbort: @Sendable (_ seq: UInt16, _ displayID: UInt32) -> Void
    private var pending: [Thumbnail] = []
    private var closed = false
    private var timer: (any DispatchSourceTimer)?

    /// `send`: one whole TLV onto the bulk stream (`sendDarkoBulkStream`, which never blocks). `onAbort`: a thumbnail
    /// a stream reset cut short, on the pacer's queue.
    init(interval: Double = DarkoStreamBulkPacer.defaultInterval, send: @escaping @Sendable (Data) -> Void,
         onAbort: @escaping @Sendable (_ seq: UInt16, _ displayID: UInt32) -> Void = { _, _ in }) {
        self.interval = max(interval, 0.001)
        transmit = send
        self.onAbort = onAbort
    }

    deinit {
        timer?.cancel()
    }

    /// One thumbnail's chunks, in order (`OverviewThumbChunk.chunks(of:…)`), after every thumbnail queued before, or in
    /// place of the same screen's that has not started.
    func enqueue(_ chunks: [OverviewThumbChunk]) {
        guard let first = chunks.first else { return }
        let thumbnail = Thumbnail(seq: first.seq, displayID: first.displayID, tlvs: chunks.map { $0.encodeTLV() })
        queue.async { [self] in
            guard !closed else { return }
            if let i = pending.lastIndex(where: { $0.displayID == thumbnail.displayID && $0.next == 0 }) {
                pending[i] = thumbnail
            } else {
                pending.append(thumbnail)
            }
            armTimer()
        }
    }

    /// One whole TLV onto the bulk stream at once, between two chunks and ahead of the thumbnails still queued: a
    /// `MENU_TREE` (`DarkoMenuBarTree.route()`'s `.bulk`) never waits behind a 512 KiB snapshot.
    func sendNow(_ tlv: Data) {
        transmit(tlv)
    }

    /// `OVERVIEW_CANCEL`: drops request `seq`'s thumbnails (0: every one), the one being sent included.
    func cancel(seq: UInt16) {
        queue.async { [self] in pending.removeAll { seq == DarkoOverviewCancel.all || $0.seq == seq } }
    }

    /// The bulk stream broke mid-session: the thumbnail being sent, whose chunks so far are garbage, is dropped and
    /// reported; the rest go on a reopened stream.
    func streamDidReset() {
        queue.async { [self] in
            guard let head = pending.first, head.next > 0 else { return }
            pending.removeFirst()
            onAbort(head.seq, head.displayID)
        }
    }

    /// The session ended: everything queued is dropped.
    func close() {
        queue.async { [self] in
            closed = true
            pending.removeAll()
            disarmTimer()
        }
    }

    // MARK: Queue

    private func armTimer() {
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        let ms = Int((interval * 1000).rounded())
        // The first chunk at once; each next one an interval after the last.
        t.schedule(deadline: .now(), repeating: .milliseconds(max(ms, 1)), leeway: .milliseconds(2))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    private func disarmTimer() {
        timer?.cancel()
        timer = nil
    }

    private func tick() {
        guard var head = pending.first else { return disarmTimer() }
        transmit(head.tlvs[head.next])
        head.next += 1
        if head.next == head.tlvs.count { pending.removeFirst() } else { pending[0] = head }
    }
}
#endif
