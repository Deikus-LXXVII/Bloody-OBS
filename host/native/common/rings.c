#include "rings.h"
#include <stdlib.h>
#include <string.h>

static _Thread_local char g_last_error[BH_ERROR_BUF_CAP];
static _Thread_local size_t g_last_error_len = 0;

static BhSourceMailbox g_mailboxes[BH_MAX_SOURCES];
static BhEventRing g_event_ring;
static _Atomic uint32_t g_event_ring_ready = 0u;

static void bh_event_ring_ensure_init(void) {
    if (atomic_load_explicit(&g_event_ring_ready, memory_order_acquire) == 2u) {
        return;
    }
    uint32_t expected = 0u;
    if (atomic_compare_exchange_strong_explicit(
            &g_event_ring_ready,
            &expected,
            1u,
            memory_order_acq_rel,
            memory_order_acquire)) {
        for (uint64_t i = 0; i < BH_EVENT_RING_CAP; ++i) {
            atomic_store_explicit(&g_event_ring.entries[i].seq, i, memory_order_relaxed);
        }
        atomic_store_explicit(&g_event_ring.head, 0u, memory_order_relaxed);
        atomic_store_explicit(&g_event_ring.tail, 0u, memory_order_relaxed);
        atomic_store_explicit(&g_event_ring_ready, 2u, memory_order_release);
    } else {
        while (atomic_load_explicit(&g_event_ring_ready, memory_order_acquire) != 2u) {
        }
    }
}

void bh_common_set_error(const char *message) {
    if (message == NULL) {
        g_last_error[0] = '\0';
        g_last_error_len = 0;
        return;
    }
    size_t len = strlen(message);
    if (len >= BH_ERROR_BUF_CAP) {
        len = BH_ERROR_BUF_CAP - 1;
    }
    memcpy(g_last_error, message, len);
    g_last_error[len] = '\0';
    g_last_error_len = len;
}

uint64_t bh_common_get_error(uint8_t *msg, size_t cap) {
    if (msg == NULL || cap == 0) {
        return (uint64_t)g_last_error_len;
    }
    size_t to_copy = g_last_error_len < cap ? g_last_error_len : cap;
    memcpy(msg, g_last_error, to_copy);
    return (uint64_t)to_copy;
}

void bh_common_reset(void) {
    for (uint32_t i = 0; i < BH_MAX_SOURCES; ++i) {
        atomic_store_explicit(&g_mailboxes[i].occupied, 0u, memory_order_relaxed);
        atomic_store_explicit(&g_mailboxes[i].version, 0u, memory_order_relaxed);
        for (size_t w = 0; w < BH_FRAME_WORDS; ++w) {
            atomic_store_explicit(&g_mailboxes[i].frame_words[w], 0u, memory_order_relaxed);
        }
    }
    for (uint64_t i = 0; i < BH_EVENT_RING_CAP; ++i) {
        atomic_store_explicit(&g_event_ring.entries[i].seq, i, memory_order_relaxed);
    }
    atomic_store_explicit(&g_event_ring.head, 0u, memory_order_relaxed);
    atomic_store_explicit(&g_event_ring.tail, 0u, memory_order_relaxed);
    atomic_store_explicit(&g_event_ring_ready, 2u, memory_order_release);
}

void bh_common_mailbox_publish(uint32_t slot_index, const BhSourceFrame *frame) {
    if (slot_index >= BH_MAX_SOURCES || frame == NULL) {
        return;
    }
    uint64_t words[BH_FRAME_WORDS];
    memset(words, 0, sizeof(words));
    memcpy(words, frame, sizeof(*frame));
    BhSourceMailbox *box = &g_mailboxes[slot_index];
    uint64_t v = atomic_load_explicit(&box->version, memory_order_relaxed);
    atomic_store_explicit(&box->version, v + 1u, memory_order_release);
    atomic_thread_fence(memory_order_release);
    for (size_t w = 0; w < BH_FRAME_WORDS; ++w) {
        atomic_store_explicit(&box->frame_words[w], words[w], memory_order_relaxed);
    }
    atomic_store_explicit(&box->occupied, 1u, memory_order_relaxed);
    atomic_store_explicit(&box->version, v + 2u, memory_order_release);
}

void bh_common_mailbox_clear(uint32_t slot_index) {
    if (slot_index >= BH_MAX_SOURCES) {
        return;
    }
    BhSourceMailbox *box = &g_mailboxes[slot_index];
    uint64_t v = atomic_load_explicit(&box->version, memory_order_relaxed);
    atomic_store_explicit(&box->version, v + 1u, memory_order_release);
    atomic_thread_fence(memory_order_release);
    atomic_store_explicit(&box->occupied, 0u, memory_order_relaxed);
    atomic_store_explicit(&box->version, v + 2u, memory_order_release);
}

uint64_t bh_common_mailbox_latch_all(BhSourceFrame *out_frames, size_t cap) {
    if (out_frames == NULL || cap == 0) {
        return 0;
    }
    uint64_t written = 0;
    for (uint32_t i = 0; i < BH_MAX_SOURCES && written < cap; ++i) {
        BhSourceMailbox *box = &g_mailboxes[i];
        uint64_t words[BH_FRAME_WORDS];
        uint32_t occupied = 0u;
        for (uint32_t tries = 0; tries < 64u; ++tries) {
            uint64_t v1 = atomic_load_explicit(&box->version, memory_order_acquire);
            if ((v1 & 1u) != 0u) {
                continue;
            }
            occupied = atomic_load_explicit(&box->occupied, memory_order_relaxed);
            if (occupied != 0u) {
                for (size_t w = 0; w < BH_FRAME_WORDS; ++w) {
                    words[w] = atomic_load_explicit(&box->frame_words[w], memory_order_relaxed);
                }
            }
            atomic_thread_fence(memory_order_acquire);
            uint64_t v2 = atomic_load_explicit(&box->version, memory_order_acquire);
            if (v1 == v2) {
                if (occupied != 0u) {
                    memcpy(&out_frames[written], words, sizeof(BhSourceFrame));
                    written += 1;
                }
                break;
            }
        }
    }
    return written;
}

void bh_common_event_push(const BhEvent *event) {
    if (event == NULL) {
        return;
    }
    bh_event_ring_ensure_init();
    uint64_t mask = BH_EVENT_RING_CAP - 1u;
    uint64_t pos = atomic_load_explicit(&g_event_ring.tail, memory_order_relaxed);
    for (;;) {
        BhEventSlot *slot = &g_event_ring.entries[pos & mask];
        uint64_t seq = atomic_load_explicit(&slot->seq, memory_order_acquire);
        int64_t diff = (int64_t)(seq - pos);
        if (diff == 0) {
            if (atomic_compare_exchange_weak_explicit(
                    &g_event_ring.tail,
                    &pos,
                    pos + 1u,
                    memory_order_relaxed,
                    memory_order_relaxed)) {
                slot->event = *event;
                atomic_store_explicit(&slot->seq, pos + 1u, memory_order_release);
                return;
            }
        } else if (diff < 0) {
            return;
        } else {
            pos = atomic_load_explicit(&g_event_ring.tail, memory_order_relaxed);
        }
    }
}

uint64_t bh_common_event_poll(BhEvent *out_events, size_t cap) {
    if (out_events == NULL || cap == 0) {
        return 0;
    }
    bh_event_ring_ensure_init();
    uint64_t mask = BH_EVENT_RING_CAP - 1u;
    uint64_t pos = atomic_load_explicit(&g_event_ring.head, memory_order_relaxed);
    uint64_t count = 0;
    while (count < cap) {
        BhEventSlot *slot = &g_event_ring.entries[pos & mask];
        uint64_t seq = atomic_load_explicit(&slot->seq, memory_order_acquire);
        int64_t diff = (int64_t)(seq - (pos + 1u));
        if (diff < 0) {
            break;
        }
        out_events[count] = slot->event;
        atomic_store_explicit(&slot->seq, pos + BH_EVENT_RING_CAP, memory_order_release);
        pos += 1u;
        count += 1u;
    }
    atomic_store_explicit(&g_event_ring.head, pos, memory_order_relaxed);
    return count;
}

int bh_pcm_ring_init(BhPcmRing *ring, size_t capacity_pow2) {
    if (ring == NULL || capacity_pow2 < 2 || (capacity_pow2 & (capacity_pow2 - 1u)) != 0) {
        return 0;
    }
    float *buffer = (float *)calloc(capacity_pow2, sizeof(float));
    if (buffer == NULL) {
        return 0;
    }
    ring->samples = buffer;
    ring->capacity_mask = capacity_pow2 - 1u;
    atomic_store_explicit(&ring->write_pos, 0u, memory_order_relaxed);
    atomic_store_explicit(&ring->read_pos, 0u, memory_order_relaxed);
    atomic_store_explicit(&ring->dropped_samples, 0u, memory_order_relaxed);
    return 1;
}

void bh_pcm_ring_free(BhPcmRing *ring) {
    if (ring == NULL) {
        return;
    }
    free(ring->samples);
    ring->samples = NULL;
    ring->capacity_mask = 0;
}

size_t bh_pcm_ring_write(BhPcmRing *ring, const float *src, size_t count) {
    if (ring == NULL || ring->samples == NULL || src == NULL || count == 0) {
        return 0;
    }
    size_t capacity = ring->capacity_mask + 1u;
    uint64_t w = atomic_load_explicit(&ring->write_pos, memory_order_relaxed);
    uint64_t r = atomic_load_explicit(&ring->read_pos, memory_order_acquire);
    size_t used = (size_t)(w - r);
    size_t free_space = capacity - used;
    size_t to_write = count < free_space ? count : free_space;
    if (count > to_write) {
        atomic_fetch_add_explicit(&ring->dropped_samples, (uint64_t)(count - to_write), memory_order_relaxed);
    }
    for (size_t i = 0; i < to_write; ++i) {
        ring->samples[(w + i) & ring->capacity_mask] = src[i];
    }
    atomic_store_explicit(&ring->write_pos, w + to_write, memory_order_release);
    return to_write;
}

size_t bh_pcm_ring_read(BhPcmRing *ring, float *dst, size_t cap) {
    if (ring == NULL || ring->samples == NULL || dst == NULL || cap == 0) {
        return 0;
    }
    uint64_t r = atomic_load_explicit(&ring->read_pos, memory_order_relaxed);
    uint64_t w = atomic_load_explicit(&ring->write_pos, memory_order_acquire);
    size_t available = (size_t)(w - r);
    size_t to_read = available < cap ? available : cap;
    for (size_t i = 0; i < to_read; ++i) {
        dst[i] = ring->samples[(r + i) & ring->capacity_mask];
    }
    atomic_store_explicit(&ring->read_pos, r + to_read, memory_order_release);
    return to_read;
}
