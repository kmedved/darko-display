// The driver's own headers (Drivers/DarkoMicrophone), for Darko Host's half of the feed and for the tests: one copy, the
// one the driver is built from.
#pragma once
#include "../../../../../Drivers/DarkoMicrophone/DarkoMicFeed.h"
#include "../../../../../Drivers/DarkoMicrophone/DarkoMicRingBuffer.h"

/// A ring on the heap (the driver's is static), and its counters, which Swift can't read from the C atomics itself.
DarkoMicRingBuffer *_Nonnull darko_mic_ring_create(void);
void darko_mic_ring_destroy(DarkoMicRingBuffer *_Nonnull ring);
uint64_t darko_mic_ring_overruns(DarkoMicRingBuffer *_Nonnull ring);
uint64_t darko_mic_ring_underruns(DarkoMicRingBuffer *_Nonnull ring);
