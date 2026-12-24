// darko-display (MIT). The iPhone's voice between Darko Host and the apps that record "Darko Microphone": a bounded,
// lock-free ring of mono Float32 frames, header-only C11. The driver (DarkoMicrophone.c) uses it, and so do
// DarkoAudio's tests (Packages/DarkoAudio/Sources/DarkoMicRingBuffer).
//
// One producer: the driver takes one 'dkfd' write at a time. The readers are the driver's real-time IO threads:
// `darko_mic_ring_read` takes no lock, allocates nothing, makes no system call and never waits.
//
// Each app that records has IO of its own over the same stretch of the device's timeline, so a read is addressed by the
// device's sample time and takes nothing away from the other readers: two apps recording at once hear the same thing.
// `readPos` is how far the furthest of them has heard.
//
// The sound is live only while its lease is. Past `leaseExpiryHostTime` (the Host died, or the iPhone went quiet), or
// after a stop, a read is pure silence, and what was still waiting is dropped: it is never heard later.
#ifndef DARKO_MIC_RING_BUFFER_H
#define DARKO_MIC_RING_BUFFER_H

#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>

/// Frames kept (a power of two): ~341 ms at 48 kHz.
#define DARKO_MIC_RING_FRAMES 16384u
/// Frames a reader leaves waiting behind its first read, and behind its first after the sound ran out: 40 ms, two of the
/// iPhone's sends, so their jitter isn't heard as gaps.
#define DARKO_MIC_RING_CUSHION 1920u

/// `anchor`: no reader has found its place yet.
#define DARKO_MIC_RING_UNANCHORED INT64_MIN

typedef struct DarkoMicRingBuffer {
    /// Frames ever written, and the end of a write under way: a slot holds frame `p` only while
    /// `reservePos - DARKO_MIC_RING_FRAMES <= p`.
    _Atomic uint64_t writePos;
    _Atomic uint64_t reservePos;
    /// Frames ever heard, or dropped unheard.
    _Atomic uint64_t readPos;
    /// Nothing before this is ever heard: where the last drain (a stop, an expired lease, a new session) left off.
    _Atomic uint64_t floorPos;
    /// The ring position of the device's sample time 0, while the sound plays.
    _Atomic int64_t anchor;
    /// Host time (the clock of `now` below) the lease runs out at; 0: none.
    _Atomic uint64_t leaseExpiryHostTime;
    _Atomic uint32_t sessionID;
    /// Times the oldest frames were dropped unheard (the ring was full), and times a reader ran out of sound.
    _Atomic uint64_t overruns;
    _Atomic uint64_t underruns;
    /// Relaxed atomics: a slot may be rewritten under a reader that fell a whole ring behind, which then notices.
    _Atomic float samples[DARKO_MIC_RING_FRAMES];
} DarkoMicRingBuffer;

/// `position` moves forward to `to`, never back.
static inline void darko_mic_ring_advance(_Atomic uint64_t *position, uint64_t to) {
    uint64_t at = atomic_load_explicit(position, memory_order_relaxed);
    while (at < to && !atomic_compare_exchange_weak_explicit(position, &at, to, memory_order_acq_rel,
                                                             memory_order_relaxed)) {}
}

/// Drops everything written so far, unheard.
static inline void darko_mic_ring_drain(DarkoMicRingBuffer *ring) {
    uint64_t end = atomic_load_explicit(&ring->writePos, memory_order_acquire);
    darko_mic_ring_advance(&ring->floorPos, end);
    darko_mic_ring_advance(&ring->readPos, end);
    atomic_store_explicit(&ring->anchor, DARKO_MIC_RING_UNANCHORED, memory_order_release);
}

static inline bool darko_mic_ring_lease_active(DarkoMicRingBuffer *ring, uint64_t now) {
    return now < atomic_load_explicit(&ring->leaseExpiryHostTime, memory_order_acquire);
}

/// Silence from the next read on, whatever was still waiting.
static inline void darko_mic_ring_stop(DarkoMicRingBuffer *ring) {
    atomic_store_explicit(&ring->leaseExpiryHostTime, 0, memory_order_release);
    atomic_store_explicit(&ring->sessionID, 0, memory_order_relaxed);
    darko_mic_ring_drain(ring);
}

/// An empty ring (before anything reads or writes it).
static inline void darko_mic_ring_init(DarkoMicRingBuffer *ring) {
    atomic_init(&ring->writePos, 0);
    atomic_init(&ring->reservePos, 0);
    atomic_init(&ring->readPos, 0);
    atomic_init(&ring->floorPos, 0);
    atomic_init(&ring->anchor, DARKO_MIC_RING_UNANCHORED);
    atomic_init(&ring->leaseExpiryHostTime, 0);
    atomic_init(&ring->sessionID, 0);
    atomic_init(&ring->overruns, 0);
    atomic_init(&ring->underruns, 0);
    for (uint32_t i = 0; i < DARKO_MIC_RING_FRAMES; i++) atomic_init(&ring->samples[i], 0.0f);
}

/// `frames` more of `sessionID`'s sound, with the lease until `leaseExpiry` (the producer). Another session's sound, or
/// this one's from before its lease ran out, is dropped first. A full ring drops its oldest frames.
static inline void darko_mic_ring_write(DarkoMicRingBuffer *ring, uint32_t sessionID, const float *frames,
                                        uint32_t count, uint64_t now, uint64_t leaseExpiry) {
    if (count > DARKO_MIC_RING_FRAMES) {
        frames += count - DARKO_MIC_RING_FRAMES;
        count = DARKO_MIC_RING_FRAMES;
    }
    if (atomic_load_explicit(&ring->sessionID, memory_order_relaxed) != sessionID
        || !darko_mic_ring_lease_active(ring, now)) {
        darko_mic_ring_drain(ring);
        atomic_store_explicit(&ring->sessionID, sessionID, memory_order_relaxed);
    }
    uint64_t start = atomic_load_explicit(&ring->writePos, memory_order_relaxed), end = start + count;
    // The slots about to change are given up before the first of them does (`darko_mic_ring_read` checks again after it
    // has copied).
    atomic_store_explicit(&ring->reservePos, end, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);
    for (uint32_t i = 0; i < count; i++) {
        atomic_store_explicit(&ring->samples[(start + i) % DARKO_MIC_RING_FRAMES], frames[i], memory_order_relaxed);
    }
    if (end > DARKO_MIC_RING_FRAMES
        && atomic_load_explicit(&ring->readPos, memory_order_acquire) < end - DARKO_MIC_RING_FRAMES) {
        darko_mic_ring_advance(&ring->readPos, end - DARKO_MIC_RING_FRAMES);
        atomic_fetch_add_explicit(&ring->overruns, 1, memory_order_relaxed);
    }
    atomic_store_explicit(&ring->writePos, end, memory_order_release);
    atomic_store_explicit(&ring->leaseExpiryHostTime, leaseExpiry, memory_order_release);
}

/// `count` frames from the device's `sampleTime` on, into `out` (a real-time IO thread). Returns how many are the
/// iPhone's: the rest are zeros.
static inline uint32_t darko_mic_ring_read(DarkoMicRingBuffer *ring, int64_t sampleTime, float *out, uint32_t count,
                                           uint64_t now) {
    for (uint32_t i = 0; i < count; i++) out[i] = 0.0f;
    if (!darko_mic_ring_lease_active(ring, now)) {
        darko_mic_ring_drain(ring);
        return 0;
    }
    uint64_t written = atomic_load_explicit(&ring->writePos, memory_order_acquire);
    int64_t anchor = atomic_load_explicit(&ring->anchor, memory_order_acquire);
    if (anchor != DARKO_MIC_RING_UNANCHORED
        && sampleTime + anchor + (int64_t)DARKO_MIC_RING_FRAMES < (int64_t)written) {
        // A whole ring behind (it dropped its oldest frames): on from the oldest one still there.
        atomic_compare_exchange_strong_explicit(&ring->anchor, &anchor, DARKO_MIC_RING_UNANCHORED,
                                                memory_order_acq_rel, memory_order_relaxed);
        anchor = DARKO_MIC_RING_UNANCHORED;
    }
    if (anchor == DARKO_MIC_RING_UNANCHORED) {
        uint64_t heard = atomic_load_explicit(&ring->readPos, memory_order_acquire);
        uint64_t wanted = (uint64_t)count + DARKO_MIC_RING_CUSHION;
        if (written < heard + (wanted < DARKO_MIC_RING_FRAMES ? wanted : DARKO_MIC_RING_FRAMES)) return 0;
        int64_t none = DARKO_MIC_RING_UNANCHORED, place = (int64_t)heard - sampleTime;
        // Another reader may have found the place first: then it is everyone's.
        anchor = atomic_compare_exchange_strong_explicit(&ring->anchor, &none, place, memory_order_acq_rel,
                                                         memory_order_acquire) ? place : none;
    }

    // [first, last): the frames asked for that are written and were never dropped.
    int64_t from = sampleTime + anchor, to = from + (int64_t)count;
    int64_t floor = (int64_t)atomic_load_explicit(&ring->floorPos, memory_order_acquire);
    int64_t first = from > floor ? from : floor, last = to < (int64_t)written ? to : (int64_t)written;
    for (int64_t p = first; p < last; p++) {
        out[p - from] = atomic_load_explicit(&ring->samples[(uint64_t)p % DARKO_MIC_RING_FRAMES],
                                             memory_order_relaxed);
    }
    // Rewritten meanwhile: those are newer frames, not these.
    atomic_thread_fence(memory_order_acquire);
    int64_t oldest = (int64_t)atomic_load_explicit(&ring->reservePos, memory_order_relaxed)
        - (int64_t)DARKO_MIC_RING_FRAMES;
    for (int64_t p = first; p < last && p < oldest; p++) out[p - from] = 0.0f;
    if (first < oldest) first = oldest;

    if (last > 0) darko_mic_ring_advance(&ring->readPos, (uint64_t)last);
    if (to > (int64_t)written) {
        // Ran out: the next read waits for the cushion again.
        if (atomic_compare_exchange_strong_explicit(&ring->anchor, &anchor, DARKO_MIC_RING_UNANCHORED,
                                                    memory_order_acq_rel, memory_order_relaxed)) {
            atomic_fetch_add_explicit(&ring->underruns, 1, memory_order_relaxed);
        }
    }
    return last > first ? (uint32_t)(last - first) : 0;
}

/// Frames written and not heard yet.
static inline uint32_t darko_mic_ring_buffered(DarkoMicRingBuffer *ring) {
    uint64_t heard = atomic_load_explicit(&ring->readPos, memory_order_acquire);
    uint64_t written = atomic_load_explicit(&ring->writePos, memory_order_acquire);
    return written > heard ? (uint32_t)(written - heard) : 0;
}

#endif
