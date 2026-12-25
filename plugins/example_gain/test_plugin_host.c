#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "bloody_plugin.h"

#if defined(_WIN32)
#include <windows.h>

typedef HMODULE PluginLibrary;

static PluginLibrary library_open(const char *path) {
    return LoadLibraryA(path);
}

static BobsPluginEntryFn library_entry(PluginLibrary library) {
    return (BobsPluginEntryFn)(void *)GetProcAddress(library, BOBS_PLUGIN_ENTRY_SYMBOL);
}

static int library_close(PluginLibrary library) {
    return FreeLibrary(library) != 0;
}
#else
#include <dlfcn.h>

typedef void *PluginLibrary;

static PluginLibrary library_open(const char *path) {
    return dlopen(path, RTLD_NOW | RTLD_LOCAL);
}

static BobsPluginEntryFn library_entry(PluginLibrary library) {
    return (BobsPluginEntryFn)dlsym(library, BOBS_PLUGIN_ENTRY_SYMBOL);
}

static int library_close(PluginLibrary library) {
    return dlclose(library) == 0;
}
#endif

#define PARAM_GAIN_DB 1u
#define SAMPLE_RATE 48000u
#define CHANNELS 2u
#define FRAMES 4u
#define SAMPLES (FRAMES * CHANNELS)
#define STATE_CAPACITY 64u
#define REQUIRE(condition) require((condition) != 0, #condition, __LINE__)

static unsigned int g_log_calls;

static void require(int passed, const char *condition, int line) {
    if (!passed) {
        fprintf(stderr, "FAIL line %d: %s\n", line, condition);
        exit(1);
    }
}

static void host_log(uint32_t level, const char *message) {
    g_log_calls++;
    printf("plugin log %u: %s\n", (unsigned int)level, message);
}

static uint64_t host_now_ns(void) {
    struct timespec now;
    if (timespec_get(&now, TIME_UTC) == 0) {
        return 0u;
    }
    return (uint64_t)now.tv_sec * 1000000000u + (uint64_t)now.tv_nsec;
}

static const float input_samples[SAMPLES] = {0.1f, -0.1f, 0.25f, -0.25f, 0.4f, -0.4f, 0.0f, 0.05f};

static void process_copy(const BobsAudioFilterVtable *vtable, void *filter, float *out) {
    memcpy(out, input_samples, sizeof(input_samples));
    vtable->process_interleaved_f32(filter, out, FRAMES);
}

static void check_amplitude(const float *out) {
    for (size_t i = 0u; i < SAMPLES; i++) {
        float expected = input_samples[i] * powf(10.0f, 6.0f / 20.0f);
        REQUIRE(fabsf(out[i] - expected) < 1e-6f);
        REQUIRE(fabsf(out[i] - input_samples[i] * 2.0f) <= fabsf(input_samples[i]) * 0.01f);
    }
}

static void check_non_finite_handling(const BobsAudioFilterVtable *vtable, void *filter) {
    float hostile[SAMPLES] = {NAN, INFINITY, -INFINITY, NAN, INFINITY, -INFINITY, NAN, 0.5f};
    vtable->process_interleaved_f32(filter, hostile, FRAMES);
    for (size_t i = 0u; i < SAMPLES; i++) {
        REQUIRE(isfinite(hostile[i]));
    }
    REQUIRE(hostile[0] == 0.0f);
    REQUIRE(hostile[1] > 0.0f);
    REQUIRE(hostile[2] < 0.0f);
    REQUIRE(vtable->set_param_f32(filter, PARAM_GAIN_DB, NAN) == 0u);
    REQUIRE(vtable->set_param_f32(filter, PARAM_GAIN_DB + 100u, 0.0f) == 0u);
}

static void check_gain_limits(const BobsAudioFilterVtable *vtable, void *filter) {
    float out[SAMPLES];
    REQUIRE(vtable->set_param_f32(filter, PARAM_GAIN_DB, INFINITY) == 1u);
    process_copy(vtable, filter, out);
    REQUIRE(fabsf(out[0] - input_samples[0] * 100.0f) < 1e-3f);
    REQUIRE(vtable->set_param_f32(filter, PARAM_GAIN_DB, -INFINITY) == 1u);
    process_copy(vtable, filter, out);
    REQUIRE(fabsf(out[0]) < 1e-4f);
}

int main(int argc, char **argv) {
    if (argc != 2) {
        fprintf(stderr, "usage: test_plugin_host <plugin library>\n");
        return 2;
    }

    PluginLibrary library = library_open(argv[1]);
    REQUIRE(library != NULL);
    BobsPluginEntryFn entry = library_entry(library);
    REQUIRE(entry != NULL);

    BobsPluginHost host = {.abi_version = BOBS_PLUGIN_ABI_VERSION + 1u, .log = host_log, .now_ns = host_now_ns};
    BobsPluginExport plugin = {0};
    REQUIRE(entry(&host, &plugin) == 0u);
    host.abi_version = BOBS_PLUGIN_ABI_VERSION;
    REQUIRE(entry(NULL, &plugin) == 0u);
    REQUIRE(entry(&host, NULL) == 0u);
    REQUIRE(entry(&host, &plugin) == 1u);

    REQUIRE(plugin.manifest.abi_version == BOBS_PLUGIN_ABI_VERSION);
    REQUIRE(plugin.manifest.kind_mask == BOBS_PLUG_AUDIO_FILTER);
    REQUIRE(strcmp(plugin.manifest.id, "com.bloodyobs.example.gain") == 0);
    REQUIRE(plugin.manifest.name != NULL && plugin.manifest.version != NULL && plugin.manifest.author != NULL);
    REQUIRE(plugin.video_filter == NULL);
    REQUIRE(plugin.shutdown != NULL);
    REQUIRE(g_log_calls == 1u);

    const BobsAudioFilterVtable *vtable = plugin.audio_filter;
    REQUIRE(vtable != NULL);
    REQUIRE(vtable->create != NULL && vtable->process_interleaved_f32 != NULL && vtable->set_param_f32 != NULL);
    REQUIRE(vtable->save_state != NULL && vtable->restore_state != NULL && vtable->destroy != NULL);
    REQUIRE(vtable->create(SAMPLE_RATE, 0u) == NULL);

    void *first = vtable->create(SAMPLE_RATE, CHANNELS);
    REQUIRE(first != NULL);
    REQUIRE(vtable->set_param_f32(first, PARAM_GAIN_DB, 6.0f) == 1u);
    float first_out[SAMPLES];
    process_copy(vtable, first, first_out);
    check_amplitude(first_out);

    uint8_t state[STATE_CAPACITY];
    size_t state_size = vtable->save_state(first, NULL, 0u);
    REQUIRE(state_size > 0u && state_size <= sizeof(state));
    REQUIRE(vtable->save_state(first, state, sizeof(state)) == state_size);

    void *second = vtable->create(SAMPLE_RATE, CHANNELS);
    REQUIRE(second != NULL);
    float second_out[SAMPLES];
    process_copy(vtable, second, second_out);
    REQUIRE(memcmp(second_out, input_samples, sizeof(input_samples)) == 0);
    REQUIRE(vtable->restore_state(second, state, state_size - 1u) == 0u);
    state[0] ^= 0xffu;
    REQUIRE(vtable->restore_state(second, state, state_size) == 0u);
    state[0] ^= 0xffu;
    REQUIRE(vtable->restore_state(second, state, state_size) == 1u);
    process_copy(vtable, second, second_out);
    REQUIRE(memcmp(first_out, second_out, sizeof(first_out)) == 0);

    check_non_finite_handling(vtable, second);
    process_copy(vtable, second, second_out);
    REQUIRE(memcmp(first_out, second_out, sizeof(first_out)) == 0);
    check_gain_limits(vtable, second);

    vtable->destroy(first);
    vtable->destroy(second);
    plugin.shutdown();
    REQUIRE(g_log_calls >= 3u);
    REQUIRE(library_close(library));
    printf("ok: plugin ABI %u host test passed\n", (unsigned int)BOBS_PLUGIN_ABI_VERSION);
    return 0;
}
