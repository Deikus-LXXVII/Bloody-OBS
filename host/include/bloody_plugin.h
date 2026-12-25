#ifndef BLOODY_PLUGIN_H
#define BLOODY_PLUGIN_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define BOBS_PLUGIN_ABI_VERSION 1u
#define BOBS_PLUGIN_ENTRY_SYMBOL "bobs_plugin_entry"

#if defined(_WIN32)
#ifdef BOBS_PLUGIN_BUILD
#define BOBS_PLUGIN_EXPORT __declspec(dllexport)
#else
#define BOBS_PLUGIN_EXPORT
#endif
#else
#define BOBS_PLUGIN_EXPORT __attribute__((visibility("default")))
#endif

#define BOBS_PLUG_SOURCE (1u << 0)
#define BOBS_PLUG_AUDIO_FILTER (1u << 1)
#define BOBS_PLUG_VIDEO_FILTER (1u << 2)
#define BOBS_PLUG_TRANSITION (1u << 3)
#define BOBS_PLUG_ENCODER (1u << 4)
#define BOBS_PLUG_OUTPUT (1u << 5)
#define BOBS_PLUG_TOOL (1u << 6)

enum {
    BOBS_LOG_INFO = 1,
    BOBS_LOG_WARNING = 2,
    BOBS_LOG_ERROR = 3
};

typedef struct BobsPluginManifest {
    uint32_t abi_version;
    uint32_t kind_mask;
    const char *id;
    const char *name;
    const char *version;
    const char *author;
} BobsPluginManifest;

typedef struct BobsPluginHost {
    size_t struct_size;
    uint32_t abi_version;
    void *ctx;
    void (*log)(void *ctx, uint32_t level, const char *message);
    uint64_t (*now_ns)(void);
} BobsPluginHost;

typedef struct BobsAudioFilterVtable {
    void *(*create)(uint32_t sample_rate, uint32_t channels);
    void (*process_interleaved_f32)(void *filter, float *samples, size_t frame_count);
    uint32_t (*set_param_f32)(void *filter, uint32_t param_id, float value);
    size_t (*save_state)(const void *filter, uint8_t *out, size_t capacity);
    uint32_t (*restore_state)(void *filter, const uint8_t *state, size_t length);
    void (*destroy)(void *filter);
} BobsAudioFilterVtable;

typedef struct BobsVideoFilterVtable {
    void *(*create)(uint32_t width, uint32_t height);
    const char *(*wgsl_source)(const void *filter);
    size_t (*pack_uniforms)(const void *filter, uint8_t *out, size_t capacity);
    void (*destroy)(void *filter);
} BobsVideoFilterVtable;

typedef struct BobsPluginExport {
    size_t struct_size;
    BobsPluginManifest manifest;
    const BobsAudioFilterVtable *audio_filter;
    const BobsVideoFilterVtable *video_filter;
    void (*shutdown)(void);
} BobsPluginExport;

typedef uint32_t (*BobsPluginEntryFn)(const BobsPluginHost *host, BobsPluginExport *out);

BOBS_PLUGIN_EXPORT uint32_t bobs_plugin_entry(const BobsPluginHost *host, BobsPluginExport *out);

#ifdef __cplusplus
}
#endif

#endif
