// DarkoEngine — All Screens thumbnails onto the bulk stream, paced (extras blueprint §1.3, §3.1; Carbon B.3, #8), and
// the M3 menu trees too large to go inline, at once (M3 blueprint §1.3).
// Derived in approach from Duo Desktop's `sendDisplaySnapshots` pacing (MIT, Copyright (c) 2026 Ben Thompson); no
// Duo code copied.

#if os(macOS)
public import Foundation
public import DarkoCore

/// Sends `OVERVIEW_THUMB` chunks one at a time, one per `interval`, onto the bulk stream (`0xDB`, bulk priority:
/// `QUICTransport.sendDarkoBulkStream`), and never onto the darko stream (`0xDA`), whose audio they would delay.
/// 8 KiB chunks every 25 ms is at most about 2.6 Mbit/s, and the transport queues them behind control and audio.
///
/// Thumbnails go first in, first out; each is whole or not at all from the Viewer's side:
/// - `cancel(seq:)` (`OVERVIEW_CANCEL`) drops that request's thumbnails, the one being sent included;
/// - `streamDidReset()` (the bulk stream broke) drops the one being sent, whose chunks so far are garbage, and reports
///   it (`onAbort`, so the Host sends `OVERVIEW_STATE failed`); the next ones go on a reopened stream;
/// - `close()` (the session ended) drops everything; nothing more is sent.
///
/// `sendNow(_:)` puts one whole TLV (a `MENU_TREE`, type `0x20`) on the stream at once, between two chunks, without
/// waiting for the thumbnails queued: a menu never waits behind a 512 KiB snapshot. Every TLV is written whole, so the
/// Viewer's deframer sees them interleaved, never mixed.
///
/// Thread-safe: every call from any thread; the work runs on the pacer's own serial queue. The timer runs only
/// while something is queued.
public final class DarkoStreamBulkPacer: @unchecked Sendable {   // state confined to `queue`
    public static let defaultInterval: Double = 0.025

    public struct Counters: Equatable, Sendable {
        public var chunksSent = 0
        public var bytesSent = 0
        public var thumbnailsQueued = 0
        public var thumbnailsCompleted = 0
        /// Dropped by `cancel(seq:)`.
        public var thumbnailsCancelled = 0
        /// Dropped mid-send by a stream reset (reported through `onAbort`).
        public var thumbnailsAborted = 0
        /// Whole TLVs sent at once (`sendNow`), and their bytes (not in `bytesSent`).
        public var immediateSent = 0
        public var immediateBytesSent = 0
        /// Whole TLVs `sendNow`'s `unless` dropped unsent.
        public var immediateDropped = 0
    }

    private struct Thumbnail {
        var seq: UInt16
        var displayID: UInt32
        var tlvs: [Data]
        var next = 0
    }

    public let interval: Double
    private let queue = DispatchQueue(label: "darko.host.bulk-pacer", qos: .utility)
    private let transmit: @Sendable (Data) -> Void
    private let onAbort: @Sendable (_ seq: UInt16, _ displayID: UInt32) -> Void
    private var pending: [Thumbnail] = []
    private var timer: (any DispatchSourceTimer)?
    private var closed = false
    private var countersStorage = Counters()

    /// `send`: one whole TLV onto the bulk stream (`sendDarkoBulkStream`). `onAbort`: a thumbnail a stream reset cut
    /// short, on the pacer's queue.
    public init(interval: Double = DarkoStreamBulkPacer.defaultInterval, send: @escaping @Sendable (Data) -> Void,
                onAbort: @escaping @Sendable (_ seq: UInt16, _ displayID: UInt32) -> Void = { _, _ in }) {
        self.interval = max(interval, 0.001)
        transmit = send
        self.onAbort = onAbort
    }

    deinit {
        timer?.cancel()
    }

    /// One thumbnail's chunks, in order (`OverviewThumbChunk.chunks(of:…)`), after every thumbnail queued before.
    public func enqueue(_ chunks: [OverviewThumbChunk]) {
        guard let first = chunks.first else { return }
        let thumbnail = Thumbnail(seq: first.seq, displayID: first.displayID, tlvs: chunks.map { $0.encodeTLV() })
        queue.async { [self] in
            guard !closed else { return }
            pending.append(thumbnail)
            countersStorage.thumbnailsQueued += 1
            armTimer()
        }
    }

    /// One whole TLV onto the bulk stream at once, ahead of the thumbnails still queued (after the chunk being sent,
    /// if any): a `MENU_TREE` (`DarkoMenuBarTree.route()`'s `.bulk`). Nothing after `close()`. `unless`, asked on the
    /// pacer's queue right before the write: true drops the TLV unsent (a menu tree whose screen locked on its way).
    public func sendNow(_ tlv: Data, unless isStale: (@Sendable () -> Bool)? = nil) {
        guard !tlv.isEmpty else { return }
        queue.async { [self] in
            guard !closed else { return }
            if let isStale, isStale() {
                countersStorage.immediateDropped += 1
                return
            }
            countersStorage.immediateSent += 1
            countersStorage.immediateBytesSent += tlv.count
            transmit(tlv)
        }
    }

    /// `OVERVIEW_CANCEL`: drops request `seq`'s thumbnails (0: every one), the one being sent included.
    public func cancel(seq: UInt16) {
        queue.async { [self] in
            let before = pending.count
            pending.removeAll { seq == DarkoOverviewCancel.all || $0.seq == seq }
            countersStorage.thumbnailsCancelled += before - pending.count
            if pending.isEmpty { disarmTimer() }
        }
    }

    /// The bulk stream broke mid-session: the thumbnail being sent is dropped and reported; the rest go on.
    public func streamDidReset() {
        queue.async { [self] in
            guard let head = pending.first, head.next > 0 else { return }
            pending.removeFirst()
            countersStorage.thumbnailsAborted += 1
            onAbort(head.seq, head.displayID)
            if pending.isEmpty { disarmTimer() }
        }
    }

    /// The session ended: everything queued is dropped, and nothing more is sent.
    public func close() {
        queue.async { [self] in
            closed = true
            pending.removeAll()
            disarmTimer()
        }
    }

    /// Blocks briefly on the pacer's queue.
    public var counters: Counters { queue.sync { countersStorage } }
    /// Thumbnails not yet fully sent. Blocks briefly on the pacer's queue.
    public var queuedThumbnails: Int { queue.sync { pending.count } }

    // MARK: Queue

    private func armTimer() {
        guard timer == nil, !pending.isEmpty else { return }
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
        guard !closed, !pending.isEmpty else {
            disarmTimer()
            return
        }
        let tlv = pending[0].tlvs[pending[0].next]
        pending[0].next += 1
        countersStorage.chunksSent += 1
        countersStorage.bytesSent += tlv.count
        transmit(tlv)
        if pending[0].next == pending[0].tlvs.count {
            pending.removeFirst()
            countersStorage.thumbnailsCompleted += 1
            if pending.isEmpty { disarmTimer() }
        }
    }
}
#endif
