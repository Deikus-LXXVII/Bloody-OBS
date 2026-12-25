#ifndef BLOODY_HOST_RINGS_H
#define BLOODY_HOST_RINGS_H

#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>
#include "bloody_host.h"

#define BH_MAX_SOURCES 128u
#define BH_EVENT_RING_CAP 256u
#define BH_ERROR_BUF_CAP 256u
#define BH_FRAME_WORDS ((sizeof(BhSourceFrame) + sizeof(uint64_t) - 1u) / sizeof(uint64_t))

typedef struct BhSourceMailbox {
    _Atomic uint64_t version;
    _Atomic uint32_t occupied;
    _Atomic uint64_t frame_words[BH_FRAME_WORDS];
} BhSourceMailbox;

typedef struct BhEventSlot {
    _Atomic uint64_t seq;
    BhEvent event;
} BhEventSlot;

typedef struct BhEventRing {
    BhEventSlot entries[BH_EVENT_RING_CAP];
    _Atomic uint64_t head;
    _Atomic uint64_t tail;
} BhEventRing;

typedef struct BhPcmRing {
    float *samples;
    size_t capacity_mask;
    _Atomic uint64_t write_pos;
    _Atomic uint64_t read_pos;
    _Atomic uint64_t dropped_samples;
} BhPcmRing;

void bh_common_set_error(const char *message);
uint64_t bh_common_get_error(uint8_t *msg, size_t cap);

void bh_common_reset(void);
void bh_common_mailbox_publish(uint32_t slot_index, const BhSourceFrame *frame);
void bh_common_mailbox_clear(uint32_t slot_index);
uint64_t bh_common_mailbox_latch_all(BhSourceFrame *out_frames, size_t cap);

void bh_common_event_push(const BhEvent *event);
uint64_t bh_common_event_poll(BhEvent *out_events, size_t cap);

int bh_pcm_ring_init(BhPcmRing *ring, size_t capacity_pow2);
void bh_pcm_ring_free(BhPcmRing *ring);
size_t bh_pcm_ring_write(BhPcmRing *ring, const float *src, size_t count);
size_t bh_pcm_ring_read(BhPcmRing *ring, float *dst, size_t cap);

#endif
