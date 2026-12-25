#include <float.h>
#include <math.h>
#include <stdatomic.h>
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

typedef HANDLE Thread;

#define THREAD_ROUTINE(name) static DWORD WINAPI name(LPVOID argument)
#define THREAD_RESULT 0u

static int thread_start(Thread *thread, LPTHREAD_START_ROUTINE routine, void *argument) {
    *thread = CreateThread(NULL, 0u, routine, argument, 0u, NULL);
    return *thread != NULL;
}

static int thread_join(Thread thread) {
    return WaitForSingleObject(thread, INFINITE) == WAIT_OBJECT_0 && CloseHandle(thread) != 0;
}
#else
#include <dlfcn.h>
#include <pthread.h>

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

typedef pthread_t Thread;

#define THREAD_ROUTINE(name) static void *name(void *argument)
#define THREAD_RESULT NULL

static int thread_start(Thread *thread, void *(*routine)(void *), void *argument) {
    return pthread_create(thread, NULL, routine, argument) == 0;
}

static int thread_join(Thread thread) {
    return pthread_join(thread, NULL) == 0;
}
#endif

#define PARAM_GAIN_DB 1u
#define SAMPLE_RATE 48000u
#define CHANNELS 2u
#define FRAMES 4u
#define SAMPLES (FRAMES * CHANNELS)
#define STATE_CAPACITY 64u
#define STRESS_ITERATIONS 2000u
#define REQUIRE(condition) require((condition) != 0, #condition, __LINE__)

typedef struct LogCounter {
    atomic_uint calls;
    int echo;
} LogCounter;

typedef struct Stress {
    const BobsAudioFilterVtable *vtable;
    void *filter;
    BobsPluginEntryFn entry;
    const BobsPluginHost *host;
} Stress;

static void require(int passed, const char *condition, int line) {
    if (!passed) {
        fprintf(stderr, "FAIL line %d: %s\n", line, condition);
        exit(1);
    }
}

static void host_log(void *ctx, uint32_t level, const char *message) {
    LogCounter *counter = ctx;
    atomic_fetch_add(&counter->calls, 1u);
    if (counter->echo) {
        printf("plugin log %u: %s\n", (unsigned int)level, message);
    }
}

static uint64_t host_now_ns(void) {
    struct timespec now;
    if (timespec_get(&now, TIME_UTC) == 0) {
        return 0u;
    }
    return (uint64_t)now.tv_sec * 1000000000u + (uint64_t)now.tv_nsec;
}

static void write_float_le(uint8_t *out, float value) {
    uint32_t bits;
    memcpy(&bits, &value, sizeof(bits));
    for (uint32_t i = 0u; i < 4u; i++) {
        out[i] = (uint8_t)(bits >> (8u * i));
    }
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

static void check_frame_count_overflow(const BobsAudioFilterVtable *vtable, void *filter) {
    float out[SAMPLES];
    memcpy(out, input_samples, sizeof(input_samples));
    REQUIRE(vtable->set_param_f32(filter, PARAM_GAIN_DB, 6.0f) == 1u);
    vtable->process_interleaved_f32(filter, out, SIZE_MAX / CHANNELS + 3u);
    REQUIRE(memcmp(out, input_samples, sizeof(input_samples)) == 0);
}

static void check_restore_rejects_bad_gain(const BobsAudioFilterVtable *vtable, void *filter) {
    const float rejected[] = {NAN, INFINITY, -INFINITY, 40.5f, -96.5f, FLT_MAX};
    const float accepted[] = {-96.0f, 40.0f, 6.0f};
    uint8_t before[STATE_CAPACITY];
    uint8_t after[STATE_CAPACITY];
    uint8_t candidate[STATE_CAPACITY];
    size_t size = vtable->save_state(filter, before, sizeof(before));
    REQUIRE(size == 8u);
    memcpy(candidate, before, size);
    for (size_t i = 0u; i < sizeof(rejected) / sizeof(rejected[0]); i++) {
        write_float_le(candidate + 4, rejected[i]);
        REQUIRE(vtable->restore_state(filter, candidate, size) == 0u);
        REQUIRE(vtable->save_state(filter, after, sizeof(after)) == size);
        REQUIRE(memcmp(before, after, size) == 0);
    }
    for (size_t i = 0u; i < sizeof(accepted) / sizeof(accepted[0]); i++) {
        write_float_le(candidate + 4, accepted[i]);
        REQUIRE(vtable->restore_state(filter, candidate, size) == 1u);
        REQUIRE(vtable->save_state(filter, after, sizeof(after)) == size);
        REQUIRE(memcmp(candidate, after, size) == 0);
    }
}

THREAD_ROUTINE(stress_audio) {
    const Stress *stress = argument;
    for (unsigned int i = 0u; i < STRESS_ITERATIONS; i++) {
        float out[SAMPLES];
        process_copy(stress->vtable, stress->filter, out);
        for (size_t sample = 0u; sample < SAMPLES; sample++) {
            REQUIRE(isfinite(out[sample]) && fabsf(out[sample]) <= fabsf(input_samples[sample]) * 100.001f);
        }
    }
    return THREAD_RESULT;
}

THREAD_ROUTINE(stress_params) {
    const Stress *stress = argument;
    for (unsigned int i = 0u; i < STRESS_ITERATIONS; i++) {
        float gain_db = (float)(i % 137u) - 96.0f;
        REQUIRE(stress->vtable->set_param_f32(stress->filter, PARAM_GAIN_DB, gain_db) == 1u);
    }
    return THREAD_RESULT;
}

THREAD_ROUTINE(stress_state) {
    const Stress *stress = argument;
    for (unsigned int i = 0u; i < STRESS_ITERATIONS; i++) {
        uint8_t state[STATE_CAPACITY];
        size_t size = stress->vtable->save_state(stress->filter, state, sizeof(state));
        REQUIRE(stress->vtable->restore_state(stress->filter, state, size) == 1u);
    }
    return THREAD_RESULT;
}

THREAD_ROUTINE(stress_reload) {
    const Stress *stress = argument;
    for (unsigned int i = 0u; i < STRESS_ITERATIONS; i++) {
        BobsPluginExport plugin = {.struct_size = sizeof(plugin)};
        REQUIRE(stress->entry(stress->host, &plugin) == 1u);
    }
    return THREAD_RESULT;
}

THREAD_ROUTINE(stress_log) {
    const Stress *stress = argument;
    for (unsigned int i = 0u; i < STRESS_ITERATIONS; i++) {
        REQUIRE(stress->vtable->create(SAMPLE_RATE, 0u) == NULL);
    }
    return THREAD_RESULT;
}

static void check_concurrent_use(BobsPluginEntryFn entry, const BobsAudioFilterVtable *vtable, void *filter) {
    LogCounter counter = {.echo = 0};
    BobsPluginHost host = {
        .struct_size = sizeof(host), .abi_version = BOBS_PLUGIN_ABI_VERSION, .ctx = &counter,
        .log = host_log, .now_ns = host_now_ns
    };
    BobsPluginExport plugin = {.struct_size = sizeof(plugin)};
    REQUIRE(entry(&host, &plugin) == 1u);
    Stress stress = {.vtable = vtable, .filter = filter, .entry = entry, .host = &host};
    Thread threads[6];
    REQUIRE(thread_start(&threads[0], stress_audio, &stress));
    REQUIRE(thread_start(&threads[1], stress_params, &stress));
    REQUIRE(thread_start(&threads[2], stress_params, &stress));
    REQUIRE(thread_start(&threads[3], stress_state, &stress));
    REQUIRE(thread_start(&threads[4], stress_reload, &stress));
    REQUIRE(thread_start(&threads[5], stress_log, &stress));
    for (size_t i = 0u; i < sizeof(threads) / sizeof(threads[0]); i++) {
        REQUIRE(thread_join(threads[i]));
    }
    REQUIRE(atomic_load(&counter.calls) == 1u + 2u * STRESS_ITERATIONS);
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

    LogCounter counter = {.echo = 1};
    BobsPluginHost host = {
        .struct_size = sizeof(host), .abi_version = BOBS_PLUGIN_ABI_VERSION + 1u, .ctx = &counter,
        .log = host_log, .now_ns = host_now_ns
    };
    BobsPluginExport plugin = {.struct_size = sizeof(plugin)};
    REQUIRE(entry(&host, &plugin) == 0u);
    host.abi_version = BOBS_PLUGIN_ABI_VERSION;
    host.struct_size = sizeof(host) - 1u;
    REQUIRE(entry(&host, &plugin) == 0u);
    host.struct_size = sizeof(host);
    plugin.struct_size = sizeof(plugin) - 1u;
    REQUIRE(entry(&host, &plugin) == 0u);
    plugin.struct_size = sizeof(plugin);
    REQUIRE(entry(NULL, &plugin) == 0u);
    REQUIRE(entry(&host, NULL) == 0u);
    REQUIRE(entry(&host, &plugin) == 1u);

    REQUIRE(plugin.struct_size == sizeof(plugin));
    REQUIRE(plugin.manifest.abi_version == BOBS_PLUGIN_ABI_VERSION);
    REQUIRE(plugin.manifest.kind_mask == BOBS_PLUG_AUDIO_FILTER);
    REQUIRE(strcmp(plugin.manifest.id, "com.bloodyobs.example.gain") == 0);
    REQUIRE(plugin.manifest.name != NULL && plugin.manifest.version != NULL && plugin.manifest.author != NULL);
    REQUIRE(plugin.video_filter == NULL);
    REQUIRE(plugin.shutdown != NULL);
    REQUIRE(atomic_load(&counter.calls) == 1u);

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
    check_frame_count_overflow(vtable, second);
    check_restore_rejects_bad_gain(vtable, second);
    check_concurrent_use(entry, vtable, second);
    REQUIRE(entry(&host, &plugin) == 1u);

    vtable->destroy(first);
    vtable->destroy(second);
    plugin.shutdown();
    REQUIRE(atomic_load(&counter.calls) >= 3u);
    REQUIRE(library_close(library));
    printf("ok: plugin ABI %u host test passed\n", (unsigned int)BOBS_PLUGIN_ABI_VERSION);
    return 0;
}
