// DarkoEngine — All Screens thumbnails onto the bulk stream, paced (extras blueprint §1.3, §3.1; Carbon B.3, #8), and
// the M3 menu trees too large to go inline, at once (M3 blueprint §1.3).
// Derived in approach from Duo Desktop's `sendDisplaySnapshots` pacing (MIT, Copyright (c) 2026 Ben Thompson); no
// Duo code copied.

#if os(macOS)
public import Foundation
public import DarkoCore
import os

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
/// Bounded (Fable 1.6): a peer can ask faster than the stream drains, so what waits is capped in bytes
/// (`maxQueuedBytes`, the unsent bytes only) and entries (`maxQueuedEntries`). A thumbnail given a `coalesceKey`
/// (`"overview:<displayID>"`) replaces, in place, a queued one with the same key that has not started: the newer
/// snapshot of a screen supersedes the older, which was never on the wire. Anything over the caps is refused
/// (`.busy`, and the Host answers `OVERVIEW_STATE busy`); one entry is always admitted into an empty queue, so a
/// single thumbnail is never refused for its size alone.
///
/// `sendNow(_:)` puts one whole TLV (a `MENU_TREE`, type `0x20`) on the stream at once, between two chunks, without
/// waiting for the thumbnails queued: a menu never waits behind a 512 KiB snapshot. Every TLV is written whole, so the
/// Viewer's deframer sees them interleaved, never mixed. Those in flight have the same caps, separately, and a newer
/// one with the same `coalesceKey` drops an older one not yet written.
///
/// Thread-safe: every call from any thread. Admission is decided at once, under a lock; the writes run on the pacer's
/// own serial queue. The timer runs only while something is queued.
public final class DarkoStreamBulkPacer: @unchecked Sendable {   // `state` behind its lock; `timer` confined to `queue`
    public static let defaultInterval: Double = 0.025
    /// Unsent thumbnail bytes held at most: four of the largest (`OverviewThumbChunk.maxTotalBytes`, 512 KiB).
    public static let defaultMaxQueuedBytes = 2 << 20
    /// Thumbnails held at most (and, separately, immediate TLVs in flight).
    public static let defaultMaxQueuedEntries = 16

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
        /// Queued thumbnails a newer one with the same key replaced before they started.
        public var thumbnailsCoalesced = 0
        /// Thumbnails refused at `enqueue`: over the byte or entry cap.
        public var thumbnailsRefused = 0
        /// Immediate TLVs a newer one with the same key superseded before their write.
        public var immediateCoalesced = 0
        /// Immediate TLVs refused at `sendNow`: over the byte or entry cap for those in flight.
        public var immediateRefused = 0
    }

    /// What `enqueue` (or `sendNow`) did with what it was given.
    public enum EnqueueOutcome: Equatable, Sendable {
        /// Queued behind what was there.
        case queued
        /// Replaced, in place, a queued one with the same key that had not started.
        case coalesced
        /// Refused: the caps are reached. Nothing of it is held.
        case busy
        /// Refused: the pacer is closed (the session ended).
        case closed
        /// Nothing to send.
        case empty

        /// Queued or coalesced: it will be sent unless cancelled.
        public var accepted: Bool { self == .queued || self == .coalesced }
    }

    private struct Thumbnail {
        var seq: UInt16
        var displayID: UInt32
        var key: String?
        var tlvs: [Data]
        var next = 0
        /// Bytes of `tlvs[next...]`.
        var unsentBytes: Int
    }

    private struct State {
        var pending: [Thumbnail] = []
        var queuedBytes = 0
        var closed = false
        var counters = Counters()
        /// Immediate TLVs handed to `queue` but not yet written (or dropped), and their bytes.
        var immediateInFlight = 0
        var immediateBytesInFlight = 0
        /// The newest immediate TLV per key: an older one still in flight is dropped at its turn.
        var immediateLatest: [String: UInt64] = [:]
        var immediateSerial: UInt64 = 0
    }

    public let interval: Double
    public let maxQueuedBytes: Int
    public let maxQueuedEntries: Int
    private let queue = DispatchQueue(label: "darko.host.bulk-pacer", qos: .utility)
    private let transmit: @Sendable (Data) -> Void
    private let onAbort: @Sendable (_ seq: UInt16, _ displayID: UInt32) -> Void
    private let state = OSAllocatedUnfairLock(initialState: State())
    private var timer: (any DispatchSourceTimer)?

    /// `send`: one whole TLV onto the bulk stream (`sendDarkoBulkStream`). `onAbort`: a thumbnail a stream reset cut
    /// short, on the pacer's queue. `maxQueuedBytes` and `maxQueuedEntries`: the caps (at least one entry).
    public init(interval: Double = DarkoStreamBulkPacer.defaultInterval,
                maxQueuedBytes: Int = DarkoStreamBulkPacer.defaultMaxQueuedBytes,
                maxQueuedEntries: Int = DarkoStreamBulkPacer.defaultMaxQueuedEntries,
                send: @escaping @Sendable (Data) -> Void,
                onAbort: @escaping @Sendable (_ seq: UInt16, _ displayID: UInt32) -> Void = { _, _ in }) {
        self.interval = max(interval, 0.001)
        self.maxQueuedBytes = max(maxQueuedBytes, 1)
        self.maxQueuedEntries = max(maxQueuedEntries, 1)
        transmit = send
        self.onAbort = onAbort
    }

    deinit {
        timer?.cancel()
    }

    /// One thumbnail's chunks, in order (`OverviewThumbChunk.chunks(of:…)`), after every thumbnail queued before, or
    /// in place of the queued, unstarted one with the same `coalesceKey`. Decided at once: `.busy` when the caps are
    /// reached (nothing is held), `.closed` after `close()`.
    @discardableResult
    public func enqueue(_ chunks: [OverviewThumbChunk], coalesceKey: String? = nil) -> EnqueueOutcome {
        guard let first = chunks.first else { return .empty }
        let tlvs = chunks.map { $0.encodeTLV() }
        let thumbnail = Thumbnail(seq: first.seq, displayID: first.displayID, key: coalesceKey, tlvs: tlvs,
                                  unsentBytes: tlvs.reduce(0) { $0 + $1.count })
        let outcome = state.withLock { s -> EnqueueOutcome in
            guard !s.closed else { return .closed }
            if let key = coalesceKey,
               let i = s.pending.lastIndex(where: { $0.key == key && $0.next == 0 }) {
                let bytes = s.queuedBytes - s.pending[i].unsentBytes + thumbnail.unsentBytes
                guard bytes <= maxQueuedBytes || s.pending.count == 1 else {
                    s.counters.thumbnailsRefused += 1
                    return .busy
                }
                s.pending[i] = thumbnail
                s.queuedBytes = bytes
                s.counters.thumbnailsCoalesced += 1
                return .coalesced
            }
            guard s.pending.isEmpty || (s.pending.count < maxQueuedEntries
                                        && s.queuedBytes + thumbnail.unsentBytes <= maxQueuedBytes) else {
                s.counters.thumbnailsRefused += 1
                return .busy
            }
            s.pending.append(thumbnail)
            s.queuedBytes += thumbnail.unsentBytes
            s.counters.thumbnailsQueued += 1
            return .queued
        }
        if outcome == .queued { queue.async { [self] in armTimer() } }
        return outcome
    }

    /// One whole TLV onto the bulk stream at once, ahead of the thumbnails still queued (after the chunk being sent,
    /// if any): a `MENU_TREE` (`DarkoMenuBarTree.route()`'s `.bulk`). Nothing after `close()`. `unless`, asked on the
    /// pacer's queue right before the write: true drops the TLV unsent (a menu tree whose screen locked on its way).
    /// `coalesceKey`: a newer TLV with the same key, given before this one's write, drops this one unsent. `.busy`
    /// when the TLVs in flight are at the caps.
    @discardableResult
    public func sendNow(_ tlv: Data, coalesceKey: String? = nil,
                        unless isStale: (@Sendable () -> Bool)? = nil) -> EnqueueOutcome {
        guard !tlv.isEmpty else { return .empty }
        let admitted = state.withLock { s -> (EnqueueOutcome, UInt64) in
            guard !s.closed else { return (.closed, 0) }
            guard s.immediateInFlight == 0 || (s.immediateInFlight < maxQueuedEntries
                                               && s.immediateBytesInFlight + tlv.count <= maxQueuedBytes) else {
                s.counters.immediateRefused += 1
                return (.busy, 0)
            }
            s.immediateInFlight += 1
            s.immediateBytesInFlight += tlv.count
            s.immediateSerial &+= 1
            var outcome = EnqueueOutcome.queued
            if let key = coalesceKey {
                if s.immediateLatest[key] != nil { outcome = .coalesced }
                s.immediateLatest[key] = s.immediateSerial
            }
            return (outcome, s.immediateSerial)
        }
        guard admitted.0.accepted else { return admitted.0 }
        let serial = admitted.1
        queue.async { [self] in
            // Held until written or dropped.
            defer {
                state.withLock {
                    $0.immediateInFlight -= 1
                    $0.immediateBytesInFlight -= tlv.count
                }
            }
            let write = state.withLock { s -> Bool in
                if let key = coalesceKey, let latest = s.immediateLatest[key] {
                    guard latest == serial else {
                        s.counters.immediateCoalesced += 1
                        return false
                    }
                    s.immediateLatest[key] = nil
                }
                return !s.closed
            }
            guard write else { return }
            if let isStale, isStale() {
                state.withLock { $0.counters.immediateDropped += 1 }
                return
            }
            state.withLock {
                $0.counters.immediateSent += 1
                $0.counters.immediateBytesSent += tlv.count
            }
            transmit(tlv)
        }
        return admitted.0
    }

    /// `OVERVIEW_CANCEL`: drops request `seq`'s thumbnails (0: every one), the one being sent included.
    public func cancel(seq: UInt16) {
        state.withLock { s in
            let before = s.pending.count
            s.pending.removeAll { seq == DarkoOverviewCancel.all || $0.seq == seq }
            s.counters.thumbnailsCancelled += before - s.pending.count
            s.queuedBytes = s.pending.reduce(0) { $0 + $1.unsentBytes }
        }
    }

    /// The bulk stream broke mid-session: the thumbnail being sent is dropped and reported; the rest go on.
    public func streamDidReset() {
        queue.async { [self] in
            let aborted = state.withLock { s -> Thumbnail? in
                guard let head = s.pending.first, head.next > 0 else { return nil }
                s.pending.removeFirst()
                s.queuedBytes -= head.unsentBytes
                s.counters.thumbnailsAborted += 1
                return head
            }
            if let aborted { onAbort(aborted.seq, aborted.displayID) }
        }
    }

    /// The session ended: everything queued is dropped, and nothing more is sent.
    public func close() {
        state.withLock { s in
            s.closed = true
            s.pending.removeAll()
            s.queuedBytes = 0
            s.immediateLatest.removeAll()
        }
        queue.async { [self] in disarmTimer() }
    }

    /// After every write already handed to the pacer's queue (`sendNow`'s): blocks briefly on that queue.
    public var counters: Counters { queue.sync { state.withLock { $0.counters } } }
    /// Thumbnails not yet fully sent. Blocks briefly on the pacer's queue.
    public var queuedThumbnails: Int { queue.sync { state.withLock { $0.pending.count } } }
    /// Their bytes not yet sent. Blocks briefly on the pacer's queue.
    public var queuedBytes: Int { queue.sync { state.withLock { $0.queuedBytes } } }

    // MARK: Queue

    private func armTimer() {
        guard timer == nil, state.withLock({ !$0.pending.isEmpty && !$0.closed }) else { return }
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
        let tlv = state.withLock { s -> Data? in
            guard !s.closed, !s.pending.isEmpty else { return nil }
            let tlv = s.pending[0].tlvs[s.pending[0].next]
            s.pending[0].tlvs[s.pending[0].next] = Data()   // sent: not held any longer
            s.pending[0].next += 1
            s.pending[0].unsentBytes -= tlv.count
            s.queuedBytes -= tlv.count
            s.counters.chunksSent += 1
            s.counters.bytesSent += tlv.count
            if s.pending[0].next == s.pending[0].tlvs.count {
                s.pending.removeFirst()
                s.counters.thumbnailsCompleted += 1
            }
            return tlv
        }
        guard let tlv else {
            disarmTimer()
            return
        }
        transmit(tlv)
    }
}
#endif
