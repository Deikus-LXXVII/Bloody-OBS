#import <Metal/Metal.h>
#import <objc/runtime.h>
#include <stdatomic.h>

#include "bloody_plugin.h"

typedef MTLCommandBufferStatus (*StatusReader)(id, SEL);

static _Atomic bool g_reports_errors;
static Method g_status_method;
static IMP g_status;

static MTLCommandBufferStatus loss_status(id commands, SEL selector) {
    return atomic_load(&g_reports_errors) ? MTLCommandBufferStatusError : ((StatusReader)g_status)(commands, selector);
}

static void *loss_create(uint32_t sample_rate, uint32_t channels) {
    (void)sample_rate;
    (void)channels;
    return &g_reports_errors;
}

static void loss_process(void *filter, float *samples, size_t frame_count) {
    (void)filter;
    (void)samples;
    (void)frame_count;
}

static uint32_t loss_set_param(void *filter, uint32_t param_id, float value) {
    (void)filter;
    (void)param_id;
    atomic_store(&g_reports_errors, value > 0.0f);
    return 1u;
}

static void loss_destroy(void *filter) {
    (void)filter;
    atomic_store(&g_reports_errors, false);
}

static void loss_shutdown(void) {
    method_setImplementation(g_status_method, g_status);
}

uint32_t bobs_plugin_entry(const BobsPluginHost *host, BobsPluginExport *out) {
    static const BobsAudioFilterVtable table = {
        .create = loss_create,
        .process_interleaved_f32 = loss_process,
        .set_param_f32 = loss_set_param,
        .destroy = loss_destroy
    };
    (void)host;
    id<MTLCommandBuffer> sample = [[MTLCreateSystemDefaultDevice() newCommandQueue] commandBuffer];
    g_status_method = class_getInstanceMethod(object_getClass(sample), @selector(status));
    if (g_status_method == NULL) {
        return 0u;
    }
    g_status = method_setImplementation(g_status_method, (IMP)loss_status);
    out->manifest = (BobsPluginManifest){.abi_version = BOBS_PLUGIN_ABI_VERSION, .kind_mask = BOBS_PLUG_AUDIO_FILTER, .id = "loss", .name = "loss", .version = "1", .author = "tests"};
    out->audio_filter = &table;
    out->shutdown = loss_shutdown;
    return 1u;
}
