#include "DarkoMicRingBuffer.h"

#include <stdlib.h>

DarkoMicRingBuffer *darko_mic_ring_create(void) {
    DarkoMicRingBuffer *ring = malloc(sizeof(*ring));
    if (ring == NULL) abort();
    darko_mic_ring_init(ring);
    return ring;
}

void darko_mic_ring_destroy(DarkoMicRingBuffer *ring) { free(ring); }

uint64_t darko_mic_ring_overruns(DarkoMicRingBuffer *ring) { return atomic_load(&ring->overruns); }
uint64_t darko_mic_ring_underruns(DarkoMicRingBuffer *ring) { return atomic_load(&ring->underruns); }
