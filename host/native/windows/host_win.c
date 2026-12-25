#include <windows.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include "bloody_host.h"
#include "rings.h"

typedef struct BhWinClock {
    uint32_t num;
    uint32_t den;
    uint64_t index;
    uint64_t start_ns;
    _Atomic uint32_t demand;
} BhWinClock;

static _Atomic uint64_t g_next_handle = 100u;
static _Atomic uint64_t g_frames = 0u;
static LARGE_INTEGER g_qpc_freq;

uint32_t bh_abi_version(void) {
    return BH_ABI_VERSION;
}

uint32_t bh_init(const BhInit *init) {
    if (init == NULL || init->abi != BH_ABI_VERSION) {
        bh_common_set_error("invalid BhInit or ABI mismatch");
        return 0u;
    }
    QueryPerformanceFrequency(&g_qpc_freq);
    bh_common_reset();
    return 1u;
}

void bh_shutdown(void) {
    bh_common_reset();
}

uint64_t bh_now_ns(void) {
    if (g_qpc_freq.QuadPart == 0) {
        QueryPerformanceFrequency(&g_qpc_freq);
    }
    LARGE_INTEGER counter;
    QueryPerformanceCounter(&counter);
    uint64_t ticks = (uint64_t)counter.QuadPart;
    uint64_t freq = (uint64_t)g_qpc_freq.QuadPart;
    uint64_t sec = ticks / freq;
    uint64_t rem = ticks % freq;
    return sec * 1000000000ull + (rem * 1000000000ull) / freq;
}

uint32_t bh_caps(BhCaps *out) {
    if (out == NULL) {
        return 0u;
    }
    memset(out, 0, sizeof(*out));
    out->os = 2u;
    out->gfx_api = 2u;
    out->encoders = (1ull << BH_BACKEND_MEDIAFOUNDATION) | (1ull << BH_BACKEND_NVENC);
    out->engines = (1ull << BH_ENGINE_CHROME);
    out->max_texture = 16384u;
    return 1u;
}

uint64_t bh_last_error(uint8_t *msg, size_t cap) {
    return bh_common_get_error(msg, cap);
}

uint32_t bh_thread_promote(uint32_t role) {
    int prio = role == BH_ROLE_AUDIO ? THREAD_PRIORITY_TIME_CRITICAL : THREAD_PRIORITY_ABOVE_NORMAL;
    return SetThreadPriority(GetCurrentThread(), prio) ? 1u : 0u;
}

uint64_t bh_events_poll(BhEvent *out, size_t cap) {
    return bh_common_event_poll(out, cap);
}

uint64_t bh_enum(uint32_t kind, BhDevice *out, size_t cap) {
    (void)kind;
    (void)out;
    (void)cap;
    return 0u;
}

uint32_t bh_permission(uint32_t kind, uint32_t request) {
    (void)kind;
    (void)request;
    return 1u;
}

uint64_t bh_clock_open(uint32_t num, uint32_t den) {
    if (num == 0u || den == 0u) {
        bh_common_set_error("invalid clock rational");
        return 0u;
    }
    BhWinClock *clk = (BhWinClock *)calloc(1, sizeof(BhWinClock));
    if (clk == NULL) {
        return 0u;
    }
    clk->num = num;
    clk->den = den;
    clk->start_ns = bh_now_ns();
    atomic_store_explicit(&clk->demand, 1u, memory_order_relaxed);
    return (uint64_t)(uintptr_t)clk;
}

void bh_clock_wait(uint64_t clock_handle, BhTick *out) {
    if (clock_handle == 0u || out == NULL) {
        return;
    }
    BhWinClock *clk = (BhWinClock *)(uintptr_t)clock_handle;
    uint64_t idx = clk->index;
    uint64_t step_ns = (uint64_t)clk->den * 1000000000ull / (uint64_t)clk->num;
    uint64_t target = clk->start_ns + idx * step_ns;
    uint64_t now = bh_now_ns();
    if (target > now) {
        uint64_t delta_ms = (target - now) / 1000000ull;
        if (delta_ms > 0u) {
            Sleep((DWORD)delta_ms);
        }
        now = bh_now_ns();
    }
    out->index = idx;
    out->target_ns = target;
    out->woke_ns = now;
    out->missed = now > target + step_ns ? (uint32_t)((now - target) / step_ns) : 0u;
    out->flags = 0u;
    clk->index = idx + 1u;
}

uint32_t bh_clock_follow(uint64_t clock_handle, uint64_t source, int64_t guard_ns) {
    (void)source;
    (void)guard_ns;
    return clock_handle != 0u ? 1u : 0u;
}

uint32_t bh_clock_demand(uint64_t clock_handle, uint32_t consumers) {
    if (clock_handle == 0u) {
        return 0u;
    }
    BhWinClock *clk = (BhWinClock *)(uintptr_t)clock_handle;
    atomic_store_explicit(&clk->demand, consumers, memory_order_release);
    return 1u;
}

void bh_clock_close(uint64_t clock_handle) {
    if (clock_handle == 0u) {
        return;
    }
    free((void *)(uintptr_t)clock_handle);
}

uint64_t bh_source_open(const BhSourceDesc *desc, const uint8_t *config, size_t config_len) {
    (void)config;
    (void)config_len;
    if (desc == NULL) {
        return 0u;
    }
    return atomic_fetch_add_explicit(&g_next_handle, 1u, memory_order_relaxed);
}

uint32_t bh_source_update(uint64_t source, const uint8_t *config, size_t config_len) {
    (void)config;
    (void)config_len;
    return source != 0u ? 1u : 0u;
}

uint32_t bh_source_active(uint64_t source, uint32_t active) {
    (void)active;
    return source != 0u ? 1u : 0u;
}

void bh_source_close(uint64_t source) {
    (void)source;
}

uint64_t bh_sources_latch(BhSourceFrame *frames, size_t cap) {
    return bh_common_mailbox_latch_all(frames, cap);
}

uint64_t bh_gfx_effect(const BhEffectDesc *desc, const uint8_t *code, size_t code_len) {
    (void)code;
    (void)code_len;
    if (desc == NULL) {
        return 0u;
    }
    return atomic_fetch_add_explicit(&g_next_handle, 1u, memory_order_relaxed);
}

uint64_t bh_gfx_image(const BhImageDesc *desc, const uint8_t *pixels, size_t len) {
    (void)pixels;
    (void)len;
    if (desc == NULL || desc->w == 0u || desc->h == 0u) {
        return 0u;
    }
    return atomic_fetch_add_explicit(&g_next_handle, 1u, memory_order_relaxed);
}

uint64_t bh_gfx_target(const BhTargetDesc *desc) {
    if (desc == NULL || desc->w == 0u || desc->h == 0u) {
        return 0u;
    }
    return atomic_fetch_add_explicit(&g_next_handle, 1u, memory_order_relaxed);
}

void bh_gfx_release(uint64_t object) {
    (void)object;
}

uint64_t bh_gfx_submit(
    const BhFramePlanHead *head,
    const BhTargetPass *passes,
    size_t n_passes,
    const BhDrawItem *items,
    size_t n_items,
    const uint8_t *uniforms,
    size_t n_uniforms
) {
    (void)passes;
    (void)n_passes;
    (void)items;
    (void)n_items;
    (void)uniforms;
    (void)n_uniforms;
    if (head == NULL || head->abi != BH_ABI_VERSION) {
        return 0u;
    }
    return atomic_fetch_add_explicit(&g_frames, 1u, memory_order_relaxed) + 1u;
}

uint32_t bh_gfx_stats(BhGfxStats *out) {
    if (out == NULL) {
        return 0u;
    }
    memset(out, 0, sizeof(*out));
    out->frames = atomic_load_explicit(&g_frames, memory_order_relaxed);
    return 1u;
}

uint64_t bh_preview_open(uint64_t ui_host, const BhRect *rect_px) {
    (void)ui_host;
    if (rect_px == NULL || rect_px->w == 0u || rect_px->h == 0u) {
        return 0u;
    }
    return atomic_fetch_add_explicit(&g_next_handle, 1u, memory_order_relaxed);
}

uint32_t bh_preview_place(uint64_t preview, const BhRect *rect_px, uint32_t visible) {
    (void)rect_px;
    (void)visible;
    return preview != 0u ? 1u : 0u;
}

void bh_preview_close(uint64_t preview) {
    (void)preview;
}

uint64_t bh_audio_open(const BhAudioDesc *desc, const uint8_t *device_uid, size_t uid_len) {
    (void)device_uid;
    (void)uid_len;
    if (desc == NULL) {
        return 0u;
    }
    return atomic_fetch_add_explicit(&g_next_handle, 1u, memory_order_relaxed);
}

uint64_t bh_audio_read(uint64_t port, float *pcm, size_t cap_samples, BhAudioStamp *stamp) {
    (void)port;
    (void)pcm;
    (void)cap_samples;
    if (stamp != NULL) {
        memset(stamp, 0, sizeof(*stamp));
    }
    return 0u;
}

uint64_t bh_audio_write(uint64_t port, const float *pcm, size_t samples, uint64_t pts_ns) {
    (void)port;
    (void)pcm;
    (void)pts_ns;
    return (uint64_t)samples;
}

uint32_t bh_audio_wait(uint64_t deadline_ns) {
    uint64_t now = bh_now_ns();
    if (deadline_ns > now) {
        uint64_t delta_ms = (deadline_ns - now) / 1000000ull;
        if (delta_ms > 0u) {
            Sleep((DWORD)delta_ms);
        }
    }
    return 1u;
}

void bh_audio_close(uint64_t port) {
    (void)port;
}

uint64_t bh_venc_open(const BhVideoEncDesc *desc) {
    if (desc == NULL || desc->w == 0u || desc->h == 0u) {
        return 0u;
    }
    return atomic_fetch_add_explicit(&g_next_handle, 1u, memory_order_relaxed);
}

uint64_t bh_venc_target(uint64_t encoder) {
    return encoder;
}

uint32_t bh_venc_control(uint64_t encoder, uint32_t op, uint64_t value) {
    (void)op;
    (void)value;
    return encoder != 0u ? 1u : 0u;
}

uint64_t bh_aenc_open(const BhAudioEncDesc *desc) {
    if (desc == NULL || desc->rate == 0u) {
        return 0u;
    }
    return atomic_fetch_add_explicit(&g_next_handle, 1u, memory_order_relaxed);
}

uint32_t bh_aenc_push(uint64_t encoder, const float *pcm, size_t samples, uint64_t pts_ns) {
    (void)pcm;
    (void)samples;
    (void)pts_ns;
    return encoder != 0u ? 1u : 0u;
}

void bh_enc_close(uint64_t encoder) {
    (void)encoder;
}

uint64_t bh_packets_read(uint32_t queue, BhPacket *heads, size_t cap_heads, uint8_t *bytes, size_t cap_bytes) {
    (void)queue;
    (void)heads;
    (void)cap_heads;
    (void)bytes;
    (void)cap_bytes;
    return 0u;
}

uint32_t bh_packets_wait(uint32_t queue, uint64_t deadline_ns) {
    (void)queue;
    return bh_audio_wait(deadline_ns);
}

uint32_t bh_web_engine_load(uint32_t engine, const uint8_t *library_path, size_t len) {
    (void)library_path;
    (void)len;
    return engine == BH_ENGINE_CHROME ? 1u : 0u;
}

uint64_t bh_web_open(const BhWebDesc *desc, const uint8_t *url, size_t url_len) {
    (void)url;
    (void)url_len;
    if (desc == NULL || desc->w == 0u || desc->h == 0u) {
        return 0u;
    }
    return atomic_fetch_add_explicit(&g_next_handle, 1u, memory_order_relaxed);
}

uint32_t bh_web_command(uint64_t source, uint32_t op, const uint8_t *arg, size_t len) {
    (void)op;
    (void)arg;
    (void)len;
    return source != 0u ? 1u : 0u;
}

uint32_t bh_web_input(uint64_t source, const BhInput *event) {
    (void)event;
    return source != 0u ? 1u : 0u;
}

uint64_t bh_vcam_open(const BhTargetDesc *desc) {
    if (desc == NULL || desc->w == 0u || desc->h == 0u) {
        return 0u;
    }
    return atomic_fetch_add_explicit(&g_next_handle, 1u, memory_order_relaxed);
}

void bh_vcam_close(uint64_t vcam) {
    (void)vcam;
}
