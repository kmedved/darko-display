// darko-display (MIT). What Darko Host and the "Darko Microphone" driver say to each other: Core Audio custom
// properties of the driver's device, their data CFPropertyLists. Header-only C11, shared with DarkoAudio, whose
// `DarkoMicFeed` (Swift) writes what `darko_mic_feed_parse` reads.
#ifndef DARKO_MIC_FEED_H
#define DARKO_MIC_FEED_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#define DARKO_MIC_DEVICE_NAME "Darko Microphone"
#define DARKO_MIC_DEVICE_UID "com.kmedved.darko-display.microphone"
#define DARKO_MIC_MODEL_UID "com.kmedved.darko-display.microphone.model"
#define DARKO_MIC_SAMPLE_RATE 48000

enum {
    /// Writable, a CFData: a `DarkoMicFeedHeader`, then 1...4096 mono Float32 frames.
    kDarkoMicPropertyFeed = 0x646B6664, // 'dkfd'
    /// Writable, a CFData or CFNumber (its value is not read): silence from the next IO cycle on.
    kDarkoMicPropertyStop = 0x646B7374, // 'dkst'
    /// Read-only, a CFDictionary: ioClients, active, bufferedFrames, underruns, overruns, leaseActive.
    kDarkoMicPropertyStatus = 0x646B7373, // 'dkss'
};

#define DARKO_MIC_FEED_MAGIC 0x444B4D31u // 'DKM1'
#define DARKO_MIC_FEED_VERSION 1u
#define DARKO_MIC_FEED_MAX_FRAMES 4096u
/// The longest lease one feed gives.
#define DARKO_MIC_FEED_MAX_LEASE_MS 2000u

/// In this Mac's own byte order, as the frames behind it.
typedef struct DarkoMicFeedHeader {
    uint32_t magic;
    uint16_t version;
    uint16_t flags; // none defined
    uint32_t sessionID; // never 0
    uint32_t leaseMS;
} DarkoMicFeedHeader;

/// Reads a feed: its header (the lease cut to its maximum) and how many frames follow it. False when it isn't one.
static inline bool darko_mic_feed_parse(const uint8_t *bytes, size_t length, DarkoMicFeedHeader *header,
                                        uint32_t *frameCount) {
    if (bytes == NULL || length <= sizeof(*header)) return false;
    memcpy(header, bytes, sizeof(*header));
    size_t samples = length - sizeof(*header);
    if (header->magic != DARKO_MIC_FEED_MAGIC || header->version != DARKO_MIC_FEED_VERSION || header->sessionID == 0
        || header->leaseMS == 0 || samples % sizeof(float) != 0
        || samples / sizeof(float) > DARKO_MIC_FEED_MAX_FRAMES) return false;
    if (header->leaseMS > DARKO_MIC_FEED_MAX_LEASE_MS) header->leaseMS = DARKO_MIC_FEED_MAX_LEASE_MS;
    *frameCount = (uint32_t)(samples / sizeof(float));
    return true;
}

#endif
