#include <float.h>
#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>

#include "bloody_plugin.h"

#define GAIN_PARAM_DB 1u
#define GAIN_MIN_DB (-96.0f)
#define GAIN_MAX_DB 40.0f
#define GAIN_MAX_CHANNELS 64u
#define GAIN_STATE_MAGIC 0x4e494147u
#define GAIN_STATE_SIZE 8u

typedef struct GainFilter {
    uint32_t channels;
    _Atomic float gain_db;
} GainFilter;

typedef union FloatBits {
    float value;
    uint32_t bits;
} FloatBits;

static BobsPluginHost g_host;
static atomic_flag g_host_lock = ATOMIC_FLAG_INIT;

static void gain_lock_host(void) {
    while (atomic_flag_test_and_set_explicit(&g_host_lock, memory_order_acquire)) {
    }
}

static void gain_unlock_host(void) {
    atomic_flag_clear_explicit(&g_host_lock, memory_order_release);
}

static void gain_store_host(BobsPluginHost host) {
    gain_lock_host();
    g_host = host;
    gain_unlock_host();
}

static BobsPluginHost gain_load_host(void) {
    gain_lock_host();
    BobsPluginHost host = g_host;
    gain_unlock_host();
    return host;
}

static void gain_log(uint32_t level, const char *message) {
    BobsPluginHost host = gain_load_host();
    if (host.log != NULL) {
        host.log(host.ctx, level, message);
    }
}

static void write_u32_le(uint8_t *out, uint32_t value) {
    for (uint32_t i = 0u; i < 4u; i++) {
        out[i] = (uint8_t)(value >> (8u * i));
    }
}

static uint32_t read_u32_le(const uint8_t *bytes) {
    uint32_t value = 0u;
    for (uint32_t i = 0u; i < 4u; i++) {
        value |= (uint32_t)bytes[i] << (8u * i);
    }
    return value;
}

static float finite_sample(float sample) {
    if (isnan(sample)) {
        return 0.0f;
    }
    return fminf(fmaxf(sample, -FLT_MAX), FLT_MAX);
}

static uint32_t gain_set_db(GainFilter *filter, float gain_db) {
    if (isnan(gain_db)) {
        return 0u;
    }
    atomic_store_explicit(&filter->gain_db, fminf(fmaxf(gain_db, GAIN_MIN_DB), GAIN_MAX_DB), memory_order_relaxed);
    return 1u;
}

static void *gain_create(uint32_t sample_rate, uint32_t channels) {
    if (sample_rate == 0u || channels == 0u || channels > GAIN_MAX_CHANNELS) {
        gain_log(BOBS_LOG_ERROR, "gain: unsupported audio format");
        return NULL;
    }
    GainFilter *filter = malloc(sizeof(*filter));
    if (filter == NULL) {
        gain_log(BOBS_LOG_ERROR, "gain: out of memory");
        return NULL;
    }
    filter->channels = channels;
    atomic_init(&filter->gain_db, 0.0f);
    return filter;
}

static void gain_process(void *instance, float *samples, size_t frame_count) {
    GainFilter *filter = instance;
    if (filter == NULL || samples == NULL || frame_count > SIZE_MAX / filter->channels) {
        return;
    }
    float gain_linear = powf(10.0f, atomic_load_explicit(&filter->gain_db, memory_order_relaxed) / 20.0f);
    size_t sample_count = frame_count * filter->channels;
    for (size_t i = 0u; i < sample_count; i++) {
        samples[i] = finite_sample(samples[i] * gain_linear);
    }
}

static uint32_t gain_set_param(void *instance, uint32_t param_id, float value) {
    if (instance == NULL || param_id != GAIN_PARAM_DB) {
        return 0u;
    }
    return gain_set_db(instance, value);
}

static size_t gain_save_state(const void *instance, uint8_t *out, size_t capacity) {
    GainFilter *filter = (GainFilter *)instance;
    if (filter == NULL) {
        return 0u;
    }
    if (out != NULL && capacity >= GAIN_STATE_SIZE) {
        FloatBits gain = {.value = atomic_load_explicit(&filter->gain_db, memory_order_relaxed)};
        write_u32_le(out, GAIN_STATE_MAGIC);
        write_u32_le(out + 4, gain.bits);
    }
    return GAIN_STATE_SIZE;
}

static uint32_t gain_restore_state(void *instance, const uint8_t *state, size_t length) {
    if (instance == NULL || state == NULL || length != GAIN_STATE_SIZE || read_u32_le(state) != GAIN_STATE_MAGIC) {
        return 0u;
    }
    FloatBits gain = {.bits = read_u32_le(state + 4)};
    if (!isfinite(gain.value) || gain.value < GAIN_MIN_DB || gain.value > GAIN_MAX_DB) {
        return 0u;
    }
    return gain_set_db(instance, gain.value);
}

static void gain_destroy(void *instance) {
    free(instance);
}

static void gain_shutdown(void) {
    gain_log(BOBS_LOG_INFO, "gain: shutdown");
    gain_store_host((BobsPluginHost){0});
}

static const BobsAudioFilterVtable gain_vtable = {
    .create = gain_create,
    .process_interleaved_f32 = gain_process,
    .set_param_f32 = gain_set_param,
    .save_state = gain_save_state,
    .restore_state = gain_restore_state,
    .destroy = gain_destroy
};

uint32_t bobs_plugin_entry(const BobsPluginHost *host, BobsPluginExport *out) {
    if (host == NULL || out == NULL || host->struct_size < sizeof(*host) || out->struct_size < sizeof(*out)
        || host->abi_version != BOBS_PLUGIN_ABI_VERSION) {
        return 0u;
    }
    gain_store_host(*host);
    *out = (BobsPluginExport){
        .struct_size = sizeof(*out),
        .manifest = {
            .abi_version = BOBS_PLUGIN_ABI_VERSION,
            .kind_mask = BOBS_PLUG_AUDIO_FILTER,
            .id = "com.bloodyobs.example.gain",
            .name = "Example Gain",
            .version = "1.0.0",
            .author = "Bloody OBS"
        },
        .audio_filter = &gain_vtable,
        .video_filter = NULL,
        .shutdown = gain_shutdown
    };
    gain_log(BOBS_LOG_INFO, "gain: loaded");
    return 1u;
}
