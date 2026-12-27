#include "capture_sck.m"
#include "fxplug_mac.m"
#include "hotkey_mac.m"
#import <AVFoundation/AVFoundation.h>
#import <ImageIO/ImageIO.h>
#import <VideoToolbox/VideoToolbox.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <os/lock.h>

#define HARNESS_KEY_F18 79u
#define HARNESS_MODIFIERS 6400u
#define HARNESS_LOW_PASS_SUBTYPE 0x6c706173u
#define HARNESS_APPLE_MANUFACTURER 0x6170706cu
#define HARNESS_EVENT_TIMEOUT_NS 5000000000ull
#define HARNESS_PREVIEW_SUBMITS 11u
#define HARNESS_STATS_CALLS 1000u
#define HARNESS_STATS_REFRESH_NS 250000000ull
#define HARNESS_EDGE 64u
#define HARNESS_RELEASE_CYCLES 6u

#define EXPECT(condition) \
    do { \
        if (!(condition)) { \
            fprintf(stderr, "%s:%d expected %s\n", __FILE__, __LINE__, #condition); \
            exit(1); \
        } \
    } while (0)

static _Atomic uint32_t g_acquired_drawables;
static _Atomic uint32_t g_presented_drawables;
static IMP g_next_drawable;
static IMP g_present_drawable;

static _Atomic uint32_t g_sorts;
static _Atomic int32_t g_live_timers;
static _Atomic uint32_t g_compute_passes;
static _Atomic uint32_t g_packets_during_stall;
static IMP g_compute_encoder;
static id<CAMetalDrawable> g_last_drawable;
static _Atomic bool g_fails_commands;
static _Atomic bool g_fails_textures;
static IMP g_command_status;
static IMP g_new_texture;

void qsort(void *base, size_t count, size_t width, int (*compare)(const void *, const void *)) {
    atomic_fetch_add(&g_sorts, 1u);
    EXPECT(mergesort(base, count, width, compare) == 0);
}

dispatch_source_t dispatch_source_create(dispatch_source_type_t type, uintptr_t handle, uintptr_t mask, dispatch_queue_t queue) {
    typedef void *(*Create)(dispatch_source_type_t, uintptr_t, uintptr_t, void *);
    atomic_fetch_add(&g_live_timers, type == DISPATCH_SOURCE_TYPE_TIMER ? 1 : 0);
    Create create = (Create)dlsym(RTLD_NEXT, "dispatch_source_create");
    return (__bridge_transfer dispatch_source_t)create(type, handle, mask, (__bridge void *)queue);
}

void dispatch_source_cancel(dispatch_source_t source) {
    atomic_fetch_sub(&g_live_timers, 1);
    ((void (*)(dispatch_source_t))dlsym(RTLD_NEXT, "dispatch_source_cancel"))(source);
}

static void harness_start(void) {
    BhInit init = {.abi = BH_ABI_VERSION};
    EXPECT(bh_init(&init) == 1u);
}

static EventRef harness_hotkey_event(uint32_t identifier, bool pressed) CF_RETURNS_RETAINED {
    EventRef event = NULL;
    EventHotKeyID hotkey = {.signature = BH_MAC_HOTKEY_SIGNATURE, .id = identifier};
    EXPECT(CreateEvent(NULL, kEventClassKeyboard, pressed ? kEventHotKeyPressed : kEventHotKeyReleased,
                       GetCurrentEventTime(), kEventAttributeNone, &event) == noErr);
    SetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID, sizeof(hotkey), &hotkey);
    return event;
}

static uint32_t harness_hotkey_identifier(uint64_t handle) {
    BhMacHotkey *hotkey = bh_mac_lookup(handle, BhMacHotkey.class);
    return hotkey != nil ? hotkey->identifier : 0u;
}

static void harness_post_hotkey(uint32_t identifier, bool pressed) {
    EventRef event = harness_hotkey_event(identifier, pressed);
    EXPECT(PostEventToQueue(GetMainEventQueue(), event, kEventPriorityStandard) == noErr);
    ReleaseEvent(event);
}

static bool harness_deliver_hotkey(uint32_t identifier) {
    EventRef event = harness_hotkey_event(identifier, true);
    OSStatus status = SendEventToEventTarget(event, GetApplicationEventTarget());
    ReleaseEvent(event);
    return status == noErr;
}

static BhEvent harness_wait_for_hotkey(uint64_t clock, uint64_t hotkey) {
    uint64_t deadline = bh_now_ns() + HARNESS_EVENT_TIMEOUT_NS;
    while (bh_now_ns() < deadline) {
        BhTick tick;
        BhEvent events[64];
        bh_clock_wait(clock, &tick);
        uint64_t count = bh_events_poll(events, 64u);
        for (uint64_t index = 0; index < count; ++index) {
            if (events[index].kind == BH_EV_HOTKEY && events[index].subject == hotkey) {
                return events[index];
            }
        }
    }
    EXPECT(!"hotkey event arrives before the timeout");
    return (BhEvent){0};
}

static void harness_check_hotkey_events(void) {
    harness_start();
    uint64_t hotkey = bh_hotkey_register(HARNESS_KEY_F18, HARNESS_MODIFIERS);
    EXPECT(hotkey != 0u);
    uint64_t clock = bh_clock_open(60u, 1u);
    harness_post_hotkey(harness_hotkey_identifier(hotkey), true);
    BhEvent down = harness_wait_for_hotkey(clock, hotkey);
    EXPECT(down.code == 1u && down.a == HARNESS_KEY_F18 && down.b == HARNESS_MODIFIERS);
    harness_post_hotkey(harness_hotkey_identifier(hotkey), false);
    BhEvent up = harness_wait_for_hotkey(clock, hotkey);
    EXPECT(up.code == 0u);
    EXPECT(bh_hotkey_unregister(hotkey) == 1u);
    bh_clock_close(clock);
    bh_shutdown();
}

static void harness_check_hotkey_handler(void) {
    harness_start();
    uint64_t first = bh_hotkey_register(HARNESS_KEY_F18, HARNESS_MODIFIERS);
    EXPECT(first != 0u);
    uint32_t stale = harness_hotkey_identifier(first);
    EXPECT(harness_deliver_hotkey(stale));
    EXPECT(bh_hotkey_unregister(first) == 1u);
    EXPECT(!harness_deliver_hotkey(stale));
    bh_shutdown();
    harness_start();
    uint64_t second = bh_hotkey_register(HARNESS_KEY_F18, HARNESS_MODIFIERS);
    EXPECT(second != 0u);
    uint32_t live = harness_hotkey_identifier(second);
    EXPECT(live != stale);
    EXPECT(harness_deliver_hotkey(live));
    uint64_t clock = bh_clock_open(60u, 1u);
    harness_wait_for_hotkey(clock, second);
    bh_clock_close(clock);
    bh_shutdown();
    EXPECT(harness_hotkey_identifier(second) == 0u);
    EXPECT(!harness_deliver_hotkey(live));
    EXPECT(!harness_deliver_hotkey(0u));
}

static OSStatus harness_supply(BhMacEffectUnit *effect, uint32_t buffers, uint32_t capacity, float *out) {
    enum { FRAMES = 4 };
    struct {
        AudioBufferList list;
        AudioBuffer more[2];
    } output = {.list.mNumberBuffers = buffers};
    for (uint32_t channel = 0; channel < buffers; ++channel) {
        output.list.mBuffers[channel] = (AudioBuffer){
            .mNumberChannels = 1,
            .mDataByteSize = capacity * (UInt32)sizeof(float),
            .mData = capacity > 0u ? out + (size_t)channel * FRAMES : NULL
        };
    }
    static const float input[FRAMES * 2] = {1.0f, 2.0f, 3.0f, 4.0f, 5.0f, 6.0f, 7.0f, 8.0f};
    effect->input = input;
    effect->inputFrames = FRAMES;
    AudioUnitRenderActionFlags flags = 0;
    AudioTimeStamp time = {0};
    OSStatus status = bh_mac_fx_supply((__bridge void *)effect, &flags, &time, 0u, FRAMES,
                                       buffers > 0u ? &output.list : NULL);
    effect->input = NULL;
    effect->inputFrames = 0u;
    return status;
}

static void harness_check_render_callback(void) {
    harness_start();
    uint64_t handle = bh_mac_fx_open_unit(kAudioUnitType_Effect, HARNESS_LOW_PASS_SUBTYPE, HARNESS_APPLE_MANUFACTURER,
                                          48000u, 2u);
    EXPECT(handle != 0u);
    BhMacEffectUnit *effect = bh_mac_lookup(handle, BhMacEffectUnit.class);
    float out[12];
    for (size_t index = 0; index < 12u; ++index) {
        out[index] = 9.0f;
    }
    EXPECT(harness_supply(effect, 3u, 4u, out) == noErr);
    EXPECT(out[0] == 1.0f && out[1] == 3.0f && out[4] == 2.0f && out[5] == 4.0f);
    for (size_t index = 8; index < 12u; ++index) {
        EXPECT(out[index] == 0.0f);
    }
    EXPECT(harness_supply(effect, 2u, 3u, out) == kAudio_ParamError);
    EXPECT(harness_supply(effect, 2u, 0u, out) == kAudio_ParamError);
    EXPECT(harness_supply(effect, 0u, 4u, out) == kAudio_ParamError);
    effect = nil;
    bh_fx_close(handle);
    bh_shutdown();
}

static id harness_next_drawable(id layer, SEL selector) {
    id drawable = ((id (*)(id, SEL))g_next_drawable)(layer, selector);
    if (drawable != nil) {
        atomic_fetch_add(&g_acquired_drawables, 1u);
    }
    return drawable;
}

static void harness_present_drawable(id commands, SEL selector, id drawable) {
    atomic_fetch_add(&g_presented_drawables, 1u);
    ((void (*)(id, SEL, id))g_present_drawable)(commands, selector, drawable);
}

static void harness_count_drawables(void) {
    Method acquire = class_getInstanceMethod(CAMetalLayer.class, @selector(nextDrawable));
    id<MTLCommandBuffer> sample = [[bh_mac_device() newCommandQueue] commandBuffer];
    Method present = class_getInstanceMethod(object_getClass(sample), @selector(presentDrawable:));
    EXPECT(acquire != NULL && present != NULL);
    g_next_drawable = method_setImplementation(acquire, (IMP)harness_next_drawable);
    g_present_drawable = method_setImplementation(present, (IMP)harness_present_drawable);
}

static void harness_check_preview_drawables(void) {
    harness_start();
    harness_count_drawables();
    BhRect rect = {.w = 320u, .h = 180u};
    uint64_t preview = bh_preview_open(0u, &rect);
    EXPECT(preview != 0u);
    uint64_t clock = bh_clock_open(60u, 1u);
    static uint8_t pixels[64 * 64 * 4];
    memset(pixels, 200, sizeof(pixels));
    BhImageDesc image = {.w = 64u, .h = 64u};
    uint64_t texture = bh_gfx_image(&image, pixels, sizeof(pixels));
    EXPECT(texture != 0u);
    BhDrawItem items[2] = {
        {.texture = texture, .sampler = 1u, .opacity = 1.0f, .xform = {5.0f, 0.0f, 0.0f, 2.8125f}, .uv = {0.0f, 0.0f, 1.0f, 1.0f}},
        {.texture = texture, .sampler = 1u, .opacity = 1.0f, .xform = {1.0f, 0.0f, 0.0f, 1.0f, 20.0f, 20.0f}, .uv = {0.0f, 0.0f, 1.0f, 1.0f}}
    };
    BhTargetPass passes[2] = {
        {.target = preview, .item_count = 1u, .load = 1u},
        {.target = preview, .first_item = 1u, .item_count = 1u, .flags = BH_PASS_PRESENT}
    };
    BhGfxStats before;
    EXPECT(bh_gfx_stats(&before) == 1u);
    for (uint32_t frame = 0; frame < HARNESS_PREVIEW_SUBMITS; ++frame) {
        BhTick tick;
        bh_clock_wait(clock, &tick);
        uint32_t pass_count = frame + 1u < HARNESS_PREVIEW_SUBMITS ? 2u : 1u;
        BhFramePlanHead head = {.abi = BH_ABI_VERSION, .pass_count = pass_count, .item_count = 2u, .tick_index = frame};
        EXPECT(bh_gfx_submit(&head, passes, pass_count, items, 2u, NULL, 0u) != 0u);
    }
    BhGfxStats after;
    EXPECT(bh_gfx_stats(&after) == 1u);
    EXPECT(after.skipped == before.skipped);
    EXPECT(atomic_load(&g_acquired_drawables) == HARNESS_PREVIEW_SUBMITS);
    EXPECT(atomic_load(&g_presented_drawables) == HARNESS_PREVIEW_SUBMITS);
    bh_preview_close(preview);
    bh_clock_close(clock);
    bh_shutdown();
}

static uint64_t harness_image(uint8_t red, uint8_t green, uint8_t blue) {
    static uint8_t pixels[HARNESS_EDGE * HARNESS_EDGE * 4u];
    for (size_t offset = 0; offset < sizeof(pixels); offset += 4u) {
        pixels[offset] = red;
        pixels[offset + 1u] = green;
        pixels[offset + 2u] = blue;
        pixels[offset + 3u] = 255u;
    }
    BhImageDesc image = {.w = HARNESS_EDGE, .h = HARNESS_EDGE, .flags = BH_MAC_FRAME_PREMULTIPLIED};
    return bh_gfx_image(&image, pixels, sizeof(pixels));
}

static BhDrawItem harness_quad(uint64_t texture, float scale) {
    return (BhDrawItem){.texture = texture, .sampler = 1u, .opacity = 1.0f, .xform = {scale, 0.0f, 0.0f, scale},
                        .uv = {0.0f, 0.0f, 1.0f, 1.0f}};
}

static void harness_submit(const BhTargetPass *passes, uint32_t n_passes, const BhDrawItem *items, uint32_t n_items) {
    BhFramePlanHead head = {.abi = BH_ABI_VERSION, .pass_count = n_passes, .item_count = n_items};
    EXPECT(bh_gfx_submit(&head, passes, n_passes, items, n_items, NULL, 0u) != 0u);
}

static uint64_t harness_encoder(uint32_t queue, uint32_t color) {
    BhVideoEncDesc desc = {.codec = BH_CODEC_H264, .backend = BH_BACKEND_VIDEOTOOLBOX, .w = 640u, .h = 640u, .fps_num = 60u,
                           .fps_den = 1u, .bitrate_kbps = 4000u, .keyint_frames = 120u, .color = color, .queue = queue};
    uint64_t encoder = bh_venc_open(&desc);
    EXPECT(encoder != 0u);
    return encoder;
}

static void harness_check_stats_sorts(void) {
    harness_start();
    BhTargetDesc desc = {.kind = BH_TARGET_CANVAS, .w = HARNESS_EDGE, .h = HARNESS_EDGE};
    uint64_t canvas = bh_gfx_target(&desc);
    BhDrawItem item = harness_quad(harness_image(9u, 9u, 9u), 1.0f);
    BhTargetPass pass = {.target = canvas, .item_count = 1u, .load = 1u, .flags = BH_PASS_PROBE_TEXEL};
    BhGfxStats stats;
    for (uint32_t frame = 0; frame < 16u; ++frame) {
        harness_submit(&pass, 1u, &item, 1u);
    }
    EXPECT(bh_gfx_stats(&stats) == 1u && stats.gpu_ns_p50 > 0u && stats.gpu_ns_p99 >= stats.gpu_ns_p50);
    uint64_t began = bh_now_ns();
    uint32_t settled = atomic_load(&g_sorts);
    for (uint32_t call = 0; call < HARNESS_STATS_CALLS; ++call) {
        uint64_t frames = stats.frames;
        if (call % 100u == 0u) {
            harness_submit(&pass, 1u, &item, 1u);
            frames += 1u;
        }
        EXPECT(bh_gfx_stats(&stats) == 1u && stats.frames == frames && stats.gpu_ns_p50 > 0u);
    }
    uint32_t allowed = (uint32_t)((bh_now_ns() - began) / HARNESS_STATS_REFRESH_NS) + 1u;
    EXPECT(atomic_load(&g_sorts) - settled <= allowed);
    bh_mac_sleep_until(bh_now_ns() + HARNESS_STATS_REFRESH_NS + 20000000u);
    harness_submit(&pass, 1u, &item, 1u);
    bh_mac_sleep_until(bh_now_ns() + 20000000u);
    uint32_t before = atomic_load(&g_sorts);
    EXPECT(bh_gfx_stats(&stats) == 1u && atomic_load(&g_sorts) == before + 1u);
    EXPECT(bh_gfx_stats(&stats) == 1u && atomic_load(&g_sorts) == before + 1u);
    bh_shutdown();
}

static id harness_compute_encoder(id commands, SEL selector) {
    atomic_fetch_add(&g_compute_passes, 1u);
    return ((id (*)(id, SEL))g_compute_encoder)(commands, selector);
}

static uint32_t harness_conversions(const BhTargetPass *passes, uint32_t n_passes, const BhDrawItem *items, uint32_t n_items) {
    uint32_t before = atomic_load(&g_compute_passes);
    harness_submit(passes, n_passes, items, n_items);
    return atomic_load(&g_compute_passes) - before;
}

static void harness_check_shared_conversion(void) {
    harness_start();
    id<MTLCommandBuffer> sample = [[bh_mac_device() newCommandQueue] commandBuffer];
    Method compute = class_getInstanceMethod(object_getClass(sample), @selector(computeCommandEncoder));
    EXPECT(compute != NULL);
    g_compute_encoder = method_setImplementation(compute, (IMP)harness_compute_encoder);
    BhTargetDesc desc = {.kind = BH_TARGET_CANVAS, .w = 640u, .h = 640u};
    uint64_t canvas = bh_gfx_target(&desc);
    uint64_t first = harness_encoder(0u, 0u);
    uint64_t twin = harness_encoder(1u, 0u);
    uint64_t full_range = harness_encoder(2u, 1u);
    BhDrawItem items[2] = {harness_quad(harness_image(200u, 40u, 20u), 10.0f), harness_quad(canvas, 1.0f)};
    BhTargetPass draw = {.target = canvas, .item_count = 1u, .load = 1u};
    BhTargetPass encodes[3] = {
        {.target = first, .pts_ns = 1000000u, .first_item = 1u, .item_count = 1u, .load = 1u, .flags = BH_PASS_ENCODE},
        {.target = twin, .pts_ns = 1000000u, .first_item = 1u, .item_count = 1u, .load = 1u, .flags = BH_PASS_ENCODE},
        {.target = full_range, .pts_ns = 1000000u, .first_item = 1u, .item_count = 1u, .load = 1u, .flags = BH_PASS_ENCODE}
    };
    BhTargetPass matching[3] = {draw, encodes[0], encodes[1]};
    BhTargetPass mixed[4] = {draw, encodes[0], encodes[2], encodes[1]};
    BhTargetPass rewritten[4] = {draw, encodes[0], draw, encodes[1]};
    EXPECT(harness_conversions(matching, 3u, items, 2u) == 1u);
    EXPECT(harness_conversions(mixed, 4u, items, 2u) == 2u);
    EXPECT(harness_conversions(rewritten, 4u, items, 2u) == 2u);
    bh_enc_close(first);
    BhGfxStats before;
    BhGfxStats after;
    EXPECT(bh_gfx_stats(&before) == 1u);
    EXPECT(harness_conversions(encodes + 1, 1u, items, 2u) == 0u);
    BhTargetPass refreshed[2] = {draw, encodes[1]};
    EXPECT(harness_conversions(refreshed, 2u, items, 2u) == 1u);
    bh_enc_close(twin);
    bh_enc_close(full_range);
    BhPacket heads[8];
    static uint8_t bytes[4000000];
    EXPECT(bh_packets_read(0u, heads, 8u, bytes, sizeof(bytes)) == 3u);
    EXPECT(bh_packets_read(1u, heads, 8u, bytes, sizeof(bytes)) == 5u);
    EXPECT(bh_packets_read(2u, heads, 8u, bytes, sizeof(bytes)) == 1u);
    EXPECT(bh_gfx_stats(&after) == 1u && after.skipped == before.skipped && after.readback_bytes == 0u);
    bh_shutdown();
}

static id harness_stalled_drawable(id layer, SEL selector) {
    atomic_fetch_add(&g_packets_during_stall, bh_packets_wait(0u, bh_now_ns() + 2u * BH_MAC_NS_PER_SECOND));
    return ((id (*)(id, SEL))g_next_drawable)(layer, selector);
}

static void harness_check_stalled_drawable(void) {
    harness_start();
    Method acquire = class_getInstanceMethod(CAMetalLayer.class, @selector(nextDrawable));
    EXPECT(acquire != NULL);
    g_next_drawable = method_setImplementation(acquire, (IMP)harness_stalled_drawable);
    BhRect rect = {.w = 320u, .h = 180u};
    uint64_t preview = bh_preview_open(0u, &rect);
    BhTargetDesc desc = {.kind = BH_TARGET_CANVAS, .w = 640u, .h = 640u};
    uint64_t canvas = bh_gfx_target(&desc);
    uint64_t encoder = harness_encoder(0u, 0u);
    BhDrawItem items[2] = {harness_quad(harness_image(20u, 200u, 40u), 10.0f), harness_quad(canvas, 1.0f)};
    BhTargetPass passes[3] = {
        {.target = canvas, .item_count = 1u, .load = 1u},
        {.target = preview, .first_item = 1u, .item_count = 1u, .load = 1u, .flags = BH_PASS_PRESENT},
        {.target = encoder, .pts_ns = 1000000u, .first_item = 1u, .item_count = 1u, .load = 1u, .flags = BH_PASS_ENCODE}
    };
    harness_submit(passes, 3u, items, 2u);
    EXPECT(atomic_load(&g_packets_during_stall) == 1u);
    bh_preview_close(preview);
    bh_enc_close(encoder);
    bh_shutdown();
}

static id harness_keep_drawable(id layer, SEL selector) {
    g_last_drawable = ((id (*)(id, SEL))g_next_drawable)(layer, selector);
    return g_last_drawable;
}

static uint32_t harness_drawable_bgra(NSUInteger x, NSUInteger y) {
    id<MTLBuffer> staging = [bh_mac_device() newBufferWithLength:4u options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> commands = [[bh_mac_device() newCommandQueue] commandBuffer];
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    [blit copyFromTexture:g_last_drawable.texture
                 sourceSlice:0
                 sourceLevel:0
                sourceOrigin:MTLOriginMake(x, y, 0)
                  sourceSize:MTLSizeMake(1, 1, 1)
                    toBuffer:staging
           destinationOffset:0
      destinationBytesPerRow:4u
    destinationBytesPerImage:4u];
    [blit endEncoding];
    [commands commit];
    [commands waitUntilCompleted];
    return *(const uint32_t *)staging.contents;
}

static void harness_check_preview_order(void) {
    harness_start();
    Method acquire = class_getInstanceMethod(CAMetalLayer.class, @selector(nextDrawable));
    EXPECT(acquire != NULL);
    g_next_drawable = method_setImplementation(acquire, (IMP)harness_keep_drawable);
    BhRect rect = {.w = HARNESS_EDGE * 2u, .h = HARNESS_EDGE};
    uint64_t preview = bh_preview_open(0u, &rect);
    BhMacPreview *shown = bh_mac_lookup(preview, BhMacPreview.class);
    shown->layer.framebufferOnly = NO;
    BhTargetDesc desc = {.kind = BH_TARGET_SCRATCH, .w = HARNESS_EDGE, .h = HARNESS_EDGE};
    uint64_t scratch = bh_gfx_target(&desc);
    BhDrawItem items[4] = {harness_quad(harness_image(255u, 0u, 0u), 1.0f), harness_quad(scratch, 1.0f),
                           harness_quad(harness_image(0u, 255u, 0u), 1.0f), harness_quad(scratch, 1.0f)};
    items[3].xform[4] = (float)HARNESS_EDGE;
    BhTargetPass passes[4] = {
        {.target = scratch, .item_count = 1u, .load = 1u},
        {.target = preview, .first_item = 1u, .item_count = 1u, .load = 1u},
        {.target = scratch, .first_item = 2u, .item_count = 1u, .load = 1u},
        {.target = preview, .first_item = 3u, .item_count = 1u, .flags = BH_PASS_PRESENT}
    };
    harness_submit(passes, 4u, items, 4u);
    bh_mac_sleep_until(bh_now_ns() + 100000000u);
    EXPECT(g_last_drawable != nil);
    EXPECT(harness_drawable_bgra(HARNESS_EDGE / 2u, HARNESS_EDGE / 2u) == 0xffff0000u);
    EXPECT(harness_drawable_bgra(HARNESS_EDGE + HARNESS_EDGE / 2u, HARNESS_EDGE / 2u) == 0xff00ff00u);
    g_last_drawable = nil;
    shown = nil;
    bh_preview_close(preview);
    bh_shutdown();
}

@interface HarnessWindow : NSWindow {
@public
    NSWindowOcclusionState shown;
}
@end

@implementation HarnessWindow
- (NSWindowOcclusionState)occlusionState {
    return shown;
}
@end

static NSMutableArray<HarnessWindow *> *g_windows;
static HarnessWindow *g_window_flipped_by_acquire;
static bool g_seen_after_acquire;
static IMP g_counted_drawable;

void *blood_mac_nswindow(uint64_t host) {
    return host >= 1u && host <= g_windows.count ? (__bridge void *)g_windows[host - 1u] : NULL;
}

static void harness_show(HarnessWindow *window, bool seen) {
    window->shown = seen ? NSWindowOcclusionStateVisible : 0;
    [NSNotificationCenter.defaultCenter postNotificationName:NSWindowDidChangeOcclusionStateNotification object:window];
}

static HarnessWindow *harness_window(void) {
    HarnessWindow *window = [[HarnessWindow alloc] initWithContentRect:NSMakeRect(0, 0, 320, 180)
                                                             styleMask:NSWindowStyleMaskTitled
                                                               backing:NSBackingStoreBuffered
                                                                 defer:YES];
    window.releasedWhenClosed = NO;
    window->shown = NSWindowOcclusionStateVisible;
    [g_windows addObject:window];
    return window;
}

static id harness_flipping_drawable(id layer, SEL selector) {
    if (g_window_flipped_by_acquire != nil) {
        harness_show(g_window_flipped_by_acquire, g_seen_after_acquire);
        g_window_flipped_by_acquire = nil;
    }
    return ((id (*)(id, SEL))g_counted_drawable)(layer, selector);
}

typedef struct HarnessDrawn {
    uint32_t acquired;
    uint32_t presented;
} HarnessDrawn;

static HarnessDrawn harness_drawn(const BhTargetPass *passes, uint32_t n_passes, const BhDrawItem *items, uint32_t n_items) {
    uint32_t acquired = atomic_load(&g_acquired_drawables);
    uint32_t presented = atomic_load(&g_presented_drawables);
    BhGfxStats before;
    BhGfxStats after;
    EXPECT(bh_gfx_stats(&before) == 1u);
    harness_submit(passes, n_passes, items, n_items);
    EXPECT(bh_gfx_stats(&after) == 1u && after.skipped == before.skipped);
    return (HarnessDrawn){atomic_load(&g_acquired_drawables) - acquired, atomic_load(&g_presented_drawables) - presented};
}

static bool harness_draws(const BhTargetPass *passes, uint32_t n_passes, const BhDrawItem *items, uint32_t n_items, uint32_t previews) {
    HarnessDrawn drawn = harness_drawn(passes, n_passes, items, n_items);
    return drawn.acquired == previews && drawn.presented == previews;
}

static uint64_t harness_wait_on_clock_ns(uint64_t clock) {
    uint64_t began = bh_now_ns();
    BhTick tick;
    bh_clock_wait(clock, &tick);
    return bh_now_ns() - began;
}

static _Atomic uint32_t g_withheld_drawables;

static id harness_withholding_drawable(id layer, SEL selector) {
    if (atomic_load(&g_withheld_drawables) > 0u) {
        atomic_fetch_sub(&g_withheld_drawables, 1u);
        return nil;
    }
    return harness_keep_drawable(layer, selector);
}

static void harness_check_missed_drawable(void) {
    harness_start();
    Method acquire = class_getInstanceMethod(CAMetalLayer.class, @selector(nextDrawable));
    EXPECT(acquire != NULL);
    g_next_drawable = method_setImplementation(acquire, (IMP)harness_withholding_drawable);
    BhRect rect = {.w = HARNESS_EDGE, .h = HARNESS_EDGE};
    uint64_t preview = bh_preview_open(0u, &rect);
    BhMacPreview *shown = bh_mac_lookup(preview, BhMacPreview.class);
    shown->layer.framebufferOnly = NO;
    BhDrawItem red = harness_quad(harness_image(255u, 0u, 0u), 1.0f);
    BhTargetPass pass = {.target = preview, .item_count = 1u, .load = 1u, .flags = BH_PASS_PRESENT};

    uint64_t lost = bh_gfx_lost_frames();
    atomic_store(&g_withheld_drawables, 1u);
    harness_submit(&pass, 1u, &red, 1u);
    EXPECT(g_last_drawable == nil && bh_gfx_lost_frames() == lost + 1u);
    harness_submit(&pass, 1u, &red, 1u);
    bh_mac_sleep_until(bh_now_ns() + 100000000u);
    EXPECT(g_last_drawable != nil && bh_gfx_lost_frames() == lost + 1u);
    EXPECT(harness_drawable_bgra(HARNESS_EDGE / 2u, HARNESS_EDGE / 2u) == 0xffff0000u);

    atomic_store(&g_withheld_drawables, 3u);
    for (uint32_t miss = 2u; miss <= 4u; ++miss) {
        harness_submit(&pass, 1u, &red, 1u);
        EXPECT(bh_gfx_lost_frames() == lost + miss);
    }

    EXPECT(bh_preview_place(preview, &rect, 0u) == 1u);
    atomic_store(&g_withheld_drawables, 1u);
    harness_submit(&pass, 1u, &red, 1u);
    EXPECT(atomic_load(&g_withheld_drawables) == 1u && bh_gfx_lost_frames() == lost + 4u);

    g_last_drawable = nil;
    shown = nil;
    bh_preview_close(preview);
    bh_shutdown();
}

static void harness_check_preview_return_shutdown(void) {
    harness_start();
    bh_mac_announce_preview_return();
    bh_shutdown();
    harness_start();
    uint64_t clock = bh_clock_open(60u, 1u);
    harness_wait_on_clock_ns(clock);
    bh_clock_demand(clock, 0u);
    EXPECT(harness_wait_on_clock_ns(clock) >= BH_MAC_NS_PER_SECOND / 2u);
    EXPECT(bh_gfx_take_preview_return() == 0u);
    bh_clock_close(clock);
    bh_shutdown();
}

static void harness_check_unseen_preview(void) {
    harness_start();
    uint64_t lost = bh_gfx_lost_frames();
    [NSApplication sharedApplication];
    g_windows = [NSMutableArray array];
    HarnessWindow *main_window = harness_window();
    HarnessWindow *projector_window = harness_window();
    harness_count_drawables();
    Method acquire = class_getInstanceMethod(CAMetalLayer.class, @selector(nextDrawable));
    g_counted_drawable = method_setImplementation(acquire, (IMP)harness_flipping_drawable);

    BhRect rect = {.w = 320u, .h = 180u};
    uint64_t preview = bh_preview_open(1u, &rect);
    uint64_t projector = bh_preview_open(2u, &rect);
    uint64_t standalone = bh_preview_open(0u, &rect);
    EXPECT(preview != 0u && projector != 0u && standalone != 0u);
    EXPECT(bh_preview_seen(preview) == 1u && bh_preview_seen(projector) == 1u);
    EXPECT(bh_preview_seen(standalone) == 1u && bh_preview_seen(standalone + 1000u) == 1u);
    EXPECT(bh_preview_shown(preview) == 1u && bh_preview_shown(standalone) == 1u && bh_preview_shown(standalone + 1000u) == 1u);

    BhTargetDesc desc = {.kind = BH_TARGET_CANVAS, .w = 640u, .h = 640u};
    uint64_t canvas = bh_gfx_target(&desc);
    uint64_t encoder = harness_encoder(0u, 0u);
    BhDrawItem items[2] = {harness_quad(harness_image(20u, 200u, 40u), 10.0f), harness_quad(canvas, 1.0f)};
    BhTargetPass both[2] = {
        {.target = preview, .first_item = 1u, .item_count = 1u, .load = 1u, .flags = BH_PASS_PRESENT},
        {.target = projector, .first_item = 1u, .item_count = 1u, .load = 1u, .flags = BH_PASS_PRESENT}
    };
    BhTargetPass recording[3] = {
        {.target = canvas, .item_count = 1u, .load = 1u},
        {.target = preview, .first_item = 1u, .item_count = 1u, .load = 1u, .flags = BH_PASS_PRESENT},
        {.target = encoder, .pts_ns = 1000000u, .first_item = 1u, .item_count = 1u, .load = 1u, .flags = BH_PASS_ENCODE}
    };

    EXPECT(harness_draws(both, 2u, items, 2u, 2u));
    harness_show(main_window, true);
    EXPECT(bh_gfx_take_preview_return() == 0u);

    harness_show(main_window, false);
    EXPECT(bh_preview_shown(preview) == 0u && bh_preview_shown(projector) == 1u);
    EXPECT(bh_preview_seen(preview) == 0u && bh_preview_seen(projector) == 1u);
    for (uint32_t frame = 0; frame < 5u; ++frame) {
        EXPECT(harness_draws(both, 2u, items, 2u, 1u));
    }
    EXPECT(harness_draws(recording, 1u, items, 2u, 0u));
    EXPECT(harness_draws(recording, 3u, items, 2u, 0u));
    harness_show(projector_window, false);
    EXPECT(harness_draws(both, 2u, items, 2u, 0u));
    EXPECT(bh_gfx_take_preview_return() == 0u);

    harness_show(main_window, true);
    EXPECT(bh_preview_shown(preview) == 1u && bh_preview_shown(projector) == 0u);
    EXPECT(bh_preview_seen(preview) == 1u && bh_preview_seen(projector) == 0u);
    EXPECT(bh_gfx_take_preview_return() == 1u);
    EXPECT(bh_gfx_take_preview_return() == 0u);
    EXPECT(harness_draws(both, 2u, items, 2u, 1u));
    harness_show(projector_window, true);
    EXPECT(bh_gfx_take_preview_return() == 1u);

    g_window_flipped_by_acquire = main_window;
    g_seen_after_acquire = false;
    EXPECT(harness_draws(both, 2u, items, 2u, 2u));
    EXPECT(harness_draws(both, 2u, items, 2u, 1u));
    g_window_flipped_by_acquire = main_window;
    g_seen_after_acquire = true;
    EXPECT(harness_draws(both, 2u, items, 2u, 1u));
    EXPECT(bh_gfx_take_preview_return() == 1u);
    EXPECT(harness_draws(both, 2u, items, 2u, 2u));

    for (uint32_t change = 0; change < 20u; ++change) {
        harness_show(main_window, false);
        harness_show(main_window, true);
    }
    EXPECT(bh_preview_seen(preview) == 1u && bh_gfx_take_preview_return() == 1u);
    EXPECT(harness_draws(both, 2u, items, 2u, 2u));

    uint64_t clock = bh_clock_open(60u, 1u);
    harness_wait_on_clock_ns(clock);
    bh_clock_demand(clock, 0u);
    harness_show(main_window, false);
    harness_show(main_window, true);
    EXPECT(harness_wait_on_clock_ns(clock) < BH_MAC_NS_PER_SECOND / 2u);
    EXPECT(bh_gfx_take_preview_return() == 1u);

    harness_show(main_window, false);
    dispatch_semaphore_t woke = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        harness_wait_on_clock_ns(clock);
        dispatch_semaphore_signal(woke);
    });
    usleep(100000);
    EXPECT(dispatch_semaphore_wait(woke, DISPATCH_TIME_NOW) != 0);
    harness_show(main_window, true);
    EXPECT(dispatch_semaphore_wait(woke, dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC)) == 0);
    EXPECT(bh_gfx_take_preview_return() == 1u);

    harness_show(main_window, false);
    EXPECT(bh_preview_seen(preview) == 0u && bh_gfx_take_preview_return() == 0u);
    main_window->shown = NSWindowOcclusionStateVisible;
    EXPECT(harness_draws(both, 2u, items, 2u, 1u));
    EXPECT(bh_preview_seen(preview) == 1u && bh_gfx_take_preview_return() == 1u);
    EXPECT(harness_draws(both, 2u, items, 2u, 2u));

    bh_preview_close(preview);
    harness_show(main_window, false);
    harness_show(main_window, true);
    EXPECT(bh_gfx_take_preview_return() == 0u);
    main_window->shown = 0;
    preview = bh_preview_open(1u, &rect);
    both[0].target = preview;
    EXPECT(bh_preview_seen(preview) == 0u && bh_gfx_take_preview_return() == 0u);
    EXPECT(harness_draws(both, 2u, items, 2u, 1u));
    harness_show(main_window, true);
    EXPECT(bh_preview_seen(preview) == 1u && bh_gfx_take_preview_return() == 1u);
    EXPECT(harness_draws(both, 2u, items, 2u, 2u));

    EXPECT(bh_preview_shown(preview) == 1u && bh_gfx_take_preview_return() == 0u);
    EXPECT(bh_preview_place(preview, &rect, 0u) == 1u);
    EXPECT(bh_preview_shown(preview) == 0u && bh_gfx_take_preview_return() == 0u);
    harness_wait_on_clock_ns(clock);
    bh_clock_demand(clock, 0u);
    EXPECT(bh_preview_place(preview, &rect, 1u) == 1u);
    EXPECT(harness_wait_on_clock_ns(clock) < BH_MAC_NS_PER_SECOND / 2u);
    EXPECT(bh_preview_shown(preview) == 1u && bh_gfx_take_preview_return() == 1u);
    EXPECT(bh_preview_place(preview, &rect, 1u) == 1u);
    EXPECT(bh_gfx_take_preview_return() == 0u);

    bh_preview_close(preview);
    bh_preview_close(projector);
    bh_preview_close(standalone);
    bh_clock_close(clock);
    bh_enc_close(encoder);
    BhPacket heads[8];
    static uint8_t bytes[4000000];
    EXPECT(bh_packets_read(0u, heads, 8u, bytes, sizeof(bytes)) == 1u);
    EXPECT(bh_gfx_lost_frames() == lost);
    bh_shutdown();
}

static MTLCommandBufferStatus harness_command_status(id commands, SEL selector) {
    return atomic_load(&g_fails_commands) ? MTLCommandBufferStatusError
                                          : ((MTLCommandBufferStatus (*)(id, SEL))g_command_status)(commands, selector);
}

static void *harness_new_texture(id device, SEL selector, MTLTextureDescriptor *descriptor) {
    return atomic_load(&g_fails_textures) ? NULL : ((void *(*)(id, SEL, id))g_new_texture)(device, selector, descriptor);
}

static uint64_t harness_try_submit(const BhTargetPass *pass, const BhDrawItem *item) {
    BhFramePlanHead head = {.abi = BH_ABI_VERSION, .pass_count = 1u, .item_count = 1u};
    uint64_t frame = bh_gfx_submit(&head, pass, 1u, item, 1u, NULL, 0u);
    bh_mac_sleep_until(bh_now_ns() + 50000000u);
    return frame;
}

static void harness_check_lost_frames(void) {
    static const char source[] =
        "#include <metal_stdlib>\n"
        "using namespace metal;\n"
        "fragment float4 effect_fs(float4 at [[position]], texture2d<float> shown [[texture(0)]]) {\n"
        "    return shown.read(uint2(at.xy));\n"
        "}\n";
    harness_start();
    id<MTLCommandBuffer> sample = [[bh_mac_device() newCommandQueue] commandBuffer];
    Method status = class_getInstanceMethod(object_getClass(sample), @selector(status));
    Method create = class_getInstanceMethod(object_getClass(bh_mac_device()), @selector(newTextureWithDescriptor:));
    EXPECT(status != NULL && create != NULL);
    g_command_status = method_setImplementation(status, (IMP)harness_command_status);
    g_new_texture = method_setImplementation(create, (IMP)harness_new_texture);
    BhEffectDesc desc = {.textures = 1u};
    uint64_t effect = bh_gfx_effect(&desc, (const uint8_t *)source, sizeof(source) - 1u);
    EXPECT(effect != 0u && effect <= UINT32_MAX);
    BhTargetDesc canvas = {.kind = BH_TARGET_CANVAS, .w = HARNESS_EDGE * 2u, .h = HARNESS_EDGE * 2u};
    BhDrawItem item = harness_quad(harness_image(9u, 9u, 9u), 1.0f);
    item.effect = (uint32_t)effect;
    BhTargetPass pass = {.target = bh_gfx_target(&canvas), .item_count = 1u, .load = 1u};
    BhDrawItem unknown = item;
    unknown.effect = 0x7fffffffu;

    uint64_t lost = bh_gfx_lost_frames();
    atomic_store(&g_fails_textures, true);
    EXPECT(harness_try_submit(&pass, &item) != 0u && bh_gfx_lost_frames() == lost + 1u);
    EXPECT(harness_try_submit(&pass, &unknown) != 0u && bh_gfx_lost_frames() == lost + 1u);
    atomic_store(&g_fails_textures, false);
    EXPECT(harness_try_submit(&pass, &item) != 0u && bh_gfx_lost_frames() == lost + 1u);

    atomic_store(&g_fails_commands, true);
    EXPECT(harness_try_submit(&pass, &item) != 0u && bh_gfx_lost_frames() == lost + 2u);
    atomic_store(&g_fails_commands, false);
    EXPECT(harness_try_submit(&pass, &item) != 0u && bh_gfx_lost_frames() == lost + 2u);
    bh_shutdown();
}

static uint64_t harness_open_text(const char *config) {
    BhSourceDesc desc = {.kind = BH_SRC_TEXT};
    uint64_t source = bh_source_open(&desc, (const uint8_t *)config, strlen(config));
    EXPECT(source != 0u);
    return source;
}

static void harness_update_text(uint64_t source, const char *config) {
    EXPECT(bh_source_update(source, (const uint8_t *)config, strlen(config)) == 1u);
}

static void harness_check_text_timer(void) {
    harness_start();
    int32_t resting = atomic_load(&g_live_timers);
    uint64_t source = harness_open_text("text=inline");
    EXPECT(atomic_load(&g_live_timers) == resting);
    harness_update_text(source, "file=/tmp/bobs-harness-missing.txt");
    EXPECT(atomic_load(&g_live_timers) == resting + 1);
    harness_update_text(source, "size=20");
    EXPECT(atomic_load(&g_live_timers) == resting + 1);
    harness_update_text(source, "file=");
    EXPECT(atomic_load(&g_live_timers) == resting);
    harness_update_text(source, "file=/tmp/bobs-harness-missing.txt");
    harness_update_text(source, "text=again");
    EXPECT(atomic_load(&g_live_timers) == resting);
    harness_update_text(source, "file=/tmp/bobs-harness-missing.txt");
    bh_source_close(source);
    EXPECT(atomic_load(&g_live_timers) == resting);
    bh_shutdown();
}

static void harness_check_png_alpha(void) {
    enum { WIDTH = 256, HEIGHT = 4 };
    static uint8_t rgba[WIDTH * HEIGHT * 4];
    static uint8_t png[65536];
    for (size_t pixel = 0; pixel < WIDTH * HEIGHT; ++pixel) {
        rgba[pixel * 4u] = (uint8_t)(255u - pixel % WIDTH);
        rgba[pixel * 4u + 1u] = (uint8_t)(pixel * 7u);
        rgba[pixel * 4u + 2u] = (uint8_t)(pixel / WIDTH * 80u);
        rgba[pixel * 4u + 3u] = (uint8_t)(pixel % WIDTH);
    }
    uint64_t written = 0u;
    EXPECT(bh_img_encode_png(rgba, sizeof(rgba), WIDTH, HEIGHT, png, sizeof(png), &written) == 1u);
    NSData *file = [NSData dataWithBytes:png length:(NSUInteger)written];
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)file, NULL);
    EXPECT(source != NULL);
    CGImageRef image = CGImageSourceCreateImageAtIndex(source, 0u, NULL);
    EXPECT(image != NULL && CGImageGetWidth(image) == WIDTH && CGImageGetHeight(image) == HEIGHT);
    EXPECT(CGImageGetAlphaInfo(image) == kCGImageAlphaLast && CGImageGetBytesPerRow(image) == WIDTH * 4u);
    NSData *decoded = (__bridge_transfer NSData *)CGDataProviderCopyData(CGImageGetDataProvider(image));
    EXPECT(decoded.length == sizeof(rgba) && memcmp(decoded.bytes, rgba, sizeof(rgba)) == 0);
    CGImageRelease(image);
    CFRelease(source);
}

#define HARNESS_PROMPT_NS 150000000ull

#define HARNESS_RATE 48000u
#define HARNESS_RING_FRAMES 65536u
#define HARNESS_CHUNK_FRAMES 8192u
#define HARNESS_LONG_AGO_NS 100000000000ull

static float g_harness_sound[HARNESS_RING_FRAMES * 2u + 2u];

static uint64_t harness_media_ns(uint64_t frame) {
    return frame * 1000000000ull / HARNESS_RATE;
}

static void harness_feed(uint64_t port, uint32_t first, uint32_t frames, uint64_t media_ns) {
    static float pcm[HARNESS_CHUNK_FRAMES * 2u];
    for (uint32_t frame = 0u; frame < frames; ++frame) {
        pcm[frame * 2u] = (float)(first + frame);
        pcm[frame * 2u + 1u] = -(float)(first + frame);
    }
    bh_mac_audio_feed_passive(port, pcm, frames, 2u, media_ns);
}

static void harness_expect_sound(uint64_t port, uint64_t frames, double first, double step, BhAudioStamp *stamp) {
    uint64_t samples = bh_audio_read(port, g_harness_sound, HARNESS_RING_FRAMES * 2u, stamp);
    EXPECT(samples == frames * 2u);
    for (uint64_t frame = 0u; frame < frames; ++frame) {
        EXPECT(g_harness_sound[frame * 2u] == (float)(first + (double)frame * step));
        EXPECT(g_harness_sound[frame * 2u + 1u] == -g_harness_sound[frame * 2u]);
    }
}

static uint64_t harness_paced_port(double speed) {
    uint64_t port = bh_mac_audio_open_passive(HARNESS_RATE, 2u);
    EXPECT(port != 0u);
    bh_mac_audio_pace_passive(port, bh_now_ns() - HARNESS_LONG_AGO_NS, 0u, speed, false);
    return port;
}

static void harness_check_paced_speed(void) {
    harness_start();
    BhAudioStamp stamp;
    uint64_t slow = harness_paced_port(0.5);
    harness_feed(slow, 0u, 1000u, 0u);
    harness_expect_sound(slow, 1998u, 0.0, 0.5, &stamp);
    harness_feed(slow, 1000u, 1000u, harness_media_ns(1000u));
    harness_expect_sound(slow, 2000u, 999.0, 0.5, &stamp);
    bh_mac_audio_finish_passive(slow);
    harness_expect_sound(slow, 2u, 1999.0, 0.0, &stamp);
    harness_expect_sound(slow, 0u, 0.0, 0.0, &stamp);
    uint64_t fast = harness_paced_port(2.0);
    harness_feed(fast, 0u, 1000u, 0u);
    harness_expect_sound(fast, 500u, 0.0, 2.0, &stamp);
    harness_feed(fast, 1000u, 1001u, harness_media_ns(1000u));
    harness_expect_sound(fast, 500u, 1000.0, 2.0, &stamp);
    bh_mac_audio_finish_passive(fast);
    harness_expect_sound(fast, 1u, 2000.0, 0.0, &stamp);
    harness_expect_sound(fast, 0u, 0.0, 0.0, &stamp);
    EXPECT(stamp.frames_total == 1001u && stamp.dropped == 0u);
}

static void harness_check_paced_hold(void) {
    harness_start();
    BhAudioStamp stamp;
    uint64_t port = harness_paced_port(1.0);
    harness_feed(port, 0u, 100u, 0u);
    harness_expect_sound(port, 100u, 0.0, 1.0, &stamp);
    bh_mac_audio_pace_passive(port, bh_now_ns() - HARNESS_LONG_AGO_NS, harness_media_ns(100u), 0.0, false);
    harness_feed(port, 100u, 100u, harness_media_ns(100u));
    harness_expect_sound(port, 0u, 0.0, 0.0, &stamp);
    bh_mac_audio_pace_passive(port, bh_now_ns() - HARNESS_LONG_AGO_NS, harness_media_ns(100u), 1.0, false);
    harness_expect_sound(port, 100u, 100.0, 1.0, &stamp);
    bh_mac_audio_pace_passive(port, bh_now_ns() + HARNESS_LONG_AGO_NS, harness_media_ns(200u), 1.0, false);
    harness_feed(port, 200u, 100u, harness_media_ns(200u));
    harness_expect_sound(port, 0u, 0.0, 0.0, &stamp);
}

static void harness_check_paced_overflow(void) {
    harness_start();
    BhAudioStamp stamp;
    uint64_t host_ns = bh_now_ns() - HARNESS_LONG_AGO_NS;
    uint64_t port = bh_mac_audio_open_passive(HARNESS_RATE, 2u);
    bh_mac_audio_pace_passive(port, host_ns, 0u, 1.0, false);
    for (uint32_t first = 0u; first < HARNESS_RING_FRAMES + 3u * HARNESS_CHUNK_FRAMES; first += HARNESS_CHUNK_FRAMES) {
        harness_feed(port, first, HARNESS_CHUNK_FRAMES, harness_media_ns(first));
    }
    harness_expect_sound(port, HARNESS_RING_FRAMES, 0.0, 1.0, &stamp);
    EXPECT(stamp.dropped == 3u * HARNESS_CHUNK_FRAMES);
    EXPECT(stamp.pts_ns + 1000u >= host_ns && stamp.pts_ns <= host_ns + 1000u);
    for (uint32_t first = 0u; first < HARNESS_RING_FRAMES + HARNESS_CHUNK_FRAMES; first += HARNESS_CHUNK_FRAMES) {
        harness_feed(port, first, HARNESS_CHUNK_FRAMES, harness_media_ns(first));
    }
    bh_mac_audio_pace_passive(port, host_ns, 5000000000ull, 1.0, true);
    harness_expect_sound(port, 0u, 0.0, 0.0, &stamp);
    harness_feed(port, 300u, 200u, 5000000000ull);
    harness_expect_sound(port, 200u, 300.0, 1.0, &stamp);
    EXPECT(stamp.pts_ns + 1000u >= host_ns && stamp.pts_ns <= host_ns + 1000u);
}

static void harness_check_unpaced_overflow(void) {
    harness_start();
    BhAudioStamp stamp;
    uint64_t base_ns = 7000000000ull;
    uint64_t port = bh_mac_audio_open_passive(HARNESS_RATE, 2u);
    for (uint32_t first = 0u; first < HARNESS_RING_FRAMES + 3u * HARNESS_CHUNK_FRAMES; first += HARNESS_CHUNK_FRAMES) {
        harness_feed(port, first, HARNESS_CHUNK_FRAMES, base_ns + harness_media_ns(first));
    }
    harness_expect_sound(port, HARNESS_RING_FRAMES, 0.0, 1.0, &stamp);
    EXPECT(stamp.dropped == 3u * HARNESS_CHUNK_FRAMES);
    EXPECT(stamp.pts_ns + 2u >= base_ns && stamp.pts_ns <= base_ns + 2u);
    harness_feed(port, 5u, 100u, 2u * base_ns);
    harness_expect_sound(port, 100u, 5.0, 1.0, &stamp);
    EXPECT(stamp.pts_ns == 2u * base_ns);
}

static void harness_check_paced_seek(void) {
    harness_start();
    BhAudioStamp stamp;
    uint64_t port = harness_paced_port(8.0);
    harness_feed(port, 0u, 10u, 0u);
    harness_expect_sound(port, 2u, 0.0, 8.0, &stamp);
    uint64_t host_ns = bh_now_ns() - HARNESS_LONG_AGO_NS;
    bh_mac_audio_pace_passive(port, host_ns, 1000000000ull, 8.0, true);
    harness_feed(port, 100u, 17u, 1000000000ull);
    harness_expect_sound(port, 2u, 100.0, 8.0, &stamp);
    bh_mac_audio_pace_passive(port, bh_now_ns(), INT64_MAX, 0.1, true);
    uint64_t before = bh_now_ns();
    harness_expect_sound(port, 0u, 0.0, 0.0, &stamp);
    EXPECT(stamp.pts_ns >= before && stamp.pts_ns <= bh_now_ns());
    uint64_t fresh = bh_mac_audio_open_passive(HARNESS_RATE, 2u);
    bh_mac_audio_pace_passive(fresh, bh_now_ns(), INT64_MAX, 8.0, true);
    before = bh_now_ns();
    harness_expect_sound(fresh, 0u, 0.0, 0.0, &stamp);
    EXPECT(stamp.pts_ns >= before && stamp.pts_ns <= bh_now_ns());
}

#define HARNESS_LOOPED_FRAMES 24000u
#define HARNESS_SLOW_START_NS 200000000ull

static IMP g_start_reading;

static void harness_sleep_until(uint64_t deadline_ns) {
    for (uint64_t now = bh_now_ns(); now < deadline_ns; now = bh_now_ns()) {
        [NSThread sleepForTimeInterval:(double)(deadline_ns - now) / 1e9];
    }
}

static BOOL harness_start_reading_slowly(id reader, SEL selector) {
    harness_sleep_until(bh_now_ns() + HARNESS_SLOW_START_NS);
    return ((BOOL (*)(id, SEL))g_start_reading)(reader, selector);
}

static NSData *harness_wav(uint32_t frames) {
    uint32_t bytes = frames * 4u;
    uint32_t header[11] = {0x46464952u, bytes + 36u, 0x45564157u, 0x20746d66u, 16u, 0x00020001u,
                           HARNESS_RATE, HARNESS_RATE * 4u, 0x00100004u, 0x61746164u, bytes};
    NSMutableData *wav = [NSMutableData dataWithBytes:header length:sizeof(header)];
    for (uint32_t frame = 0u; frame < frames; ++frame) {
        int16_t pair[2] = {(int16_t)frame, (int16_t)-(int32_t)frame};
        [wav appendBytes:pair length:sizeof(pair)];
    }
    return wav;
}

static uint64_t harness_announced_port(uint64_t source) {
    uint64_t deadline = bh_now_ns() + HARNESS_EVENT_TIMEOUT_NS;
    while (bh_now_ns() < deadline) {
        BhEvent event;
        if (bh_events_poll(&event, 1u) == 0u) {
            harness_sleep_until(bh_now_ns() + 1000000u);
        } else if (event.kind == BH_EV_WEB_AUDIO_PORT && event.subject == source) {
            return event.a;
        }
    }
    return 0u;
}

static void harness_check_loop_tail(void) {
    harness_start();
    Method start = class_getInstanceMethod(AVAssetReader.class, @selector(startReading));
    g_start_reading = method_setImplementation(start, (IMP)harness_start_reading_slowly);
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    path = [path stringByAppendingPathExtension:@"wav"];
    EXPECT([harness_wav(HARNESS_LOOPED_FRAMES) writeToFile:path atomically:YES]);
    NSData *config = [[NSString stringWithFormat:@"path=%@\nloop=1", path] dataUsingEncoding:NSUTF8StringEncoding];
    BhSourceDesc desc = {.kind = BH_SRC_MEDIA};
    uint64_t source = bh_source_open(&desc, config.bytes, config.length);
    uint64_t port = harness_announced_port(source);
    BhAudioStamp stamp = {0};
    float first[2];
    uint64_t samples = 0u;
    uint64_t deadline = bh_now_ns() + HARNESS_EVENT_TIMEOUT_NS;
    while (samples == 0u && bh_now_ns() < deadline) {
        samples = bh_audio_read(port, first, 2u, &stamp);
    }
    [NSFileManager.defaultManager removeItemAtPath:path error:nil];
    EXPECT(samples == 2u && first[0] == 0.0f);
    uint64_t pass_end = stamp.pts_ns + harness_media_ns(HARNESS_LOOPED_FRAMES);
    harness_sleep_until(MAX(pass_end, bh_now_ns()) + HARNESS_SLOW_START_NS / 4u);
    uint64_t tail = bh_audio_read(port, g_harness_sound, (HARNESS_LOOPED_FRAMES - 1u) * 2u, &stamp);
    EXPECT(tail == (HARNESS_LOOPED_FRAMES - 1u) * 2u);
    EXPECT(g_harness_sound[tail - 2u] * 32768.0f == (float)(HARNESS_LOOPED_FRAMES - 1u));
    bh_source_close(source);
}

typedef struct HarnessCapture {
    _Atomic uint32_t starts;
    _Atomic uint32_t stops;
    _Atomic uint32_t overlaps;
    _Atomic uint32_t running;
    _Atomic uint32_t changing;
    _Atomic uint32_t failures_left;
    _Atomic uint32_t stuck;
    useconds_t change_us;
} HarnessCapture;

static BhMacCaptureChange harness_change(HarnessCapture *capture) {
    return ^(BOOL active, void (^finished)(NSError *)) {
        atomic_fetch_add(active ? &capture->starts : &capture->stops, 1u);
        atomic_fetch_add(&capture->overlaps, atomic_exchange(&capture->changing, 1u));
        if (atomic_load(&capture->stuck) != 0u) {
            return;
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)capture->change_us * 1000),
                       dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            bool refused = active && atomic_load(&capture->failures_left) > 0u;
            if (refused) {
                atomic_fetch_sub(&capture->failures_left, 1u);
            }
            atomic_store(&capture->running, active && !refused ? 1u : 0u);
            atomic_store(&capture->changing, 0u);
            finished(refused ? [NSError errorWithDomain:SCStreamErrorDomain code:SCStreamErrorFailedToStart userInfo:nil] : nil);
        });
    };
}

static uint64_t harness_open_capture(HarnessCapture *capture) {
    BhMacSource *source = bh_mac_source_create(BH_SRC_DISPLAY);
    EXPECT(source != nil);
    atomic_store(&capture->running, 1u);
    EXPECT(bh_mac_install_switch(source, dispatch_group_create(), nil, harness_change(capture)));
    return source->handle;
}

static uint64_t harness_open_camera(HarnessCapture *capture, NSString *camera) {
    uint64_t began = bh_now_ns();
    BhMacSource *source = bh_mac_source_create(BH_SRC_CAMERA);
    EXPECT(source != nil);
    dispatch_group_t predecessor = bh_mac_stopping_camera(camera);
    atomic_store(&capture->running, predecessor == nil ? 1u : 0u);
    EXPECT(bh_mac_install_camera(source, camera, predecessor, harness_change(capture)));
    EXPECT(bh_source_starting(source->handle) == (predecessor == nil ? 0u : 1u));
    EXPECT(bh_now_ns() - began < HARNESS_PROMPT_NS);
    return source->handle;
}

static void harness_close_promptly(uint64_t source) {
    uint64_t began = bh_now_ns();
    bh_source_close(source);
    EXPECT(bh_now_ns() - began < HARNESS_PROMPT_NS);
}

static void harness_wait_until_settled(uint64_t source) {
    uint64_t deadline = bh_now_ns() + HARNESS_EVENT_TIMEOUT_NS;
    while (bh_source_starting(source) != 0u) {
        EXPECT(bh_now_ns() < deadline);
        usleep(500);
    }
}

static void harness_check_capture_switch(void) {
    enum { SOURCES = 4, SWITCHES = 201 };
    static HarnessCapture captures[SOURCES];
    uint64_t sources[SOURCES];
    harness_start();
    for (uint32_t index = 0; index < SOURCES; ++index) {
        captures[index].change_us = 20000u;
        sources[index] = harness_open_capture(&captures[index]);
        EXPECT(bh_source_starting(sources[index]) == 0u);
        EXPECT(bh_source_active(sources[index], 0u) == 1u);
        EXPECT(atomic_load(&captures[index].running) == 1u);
        EXPECT(bh_source_active(sources[index], 1u) == 1u);
        EXPECT(bh_source_starting(sources[index]) == 1u);
    }
    for (uint32_t index = 0; index < SOURCES; ++index) {
        harness_wait_until_settled(sources[index]);
        EXPECT(atomic_load(&captures[index].running) == 1u);
        EXPECT(atomic_load(&captures[index].stops) == 1u && atomic_load(&captures[index].starts) == 1u);
    }
    for (uint32_t change = 0; change < SWITCHES; ++change) {
        for (uint32_t index = 0; index < SOURCES; ++index) {
            EXPECT(bh_source_active(sources[index], (change + index) % 2u) == 1u);
        }
        usleep(1000);
    }
    for (uint32_t index = 0; index < SOURCES; ++index) {
        harness_wait_until_settled(sources[index]);
        EXPECT(index % 2u == 0u || atomic_load(&captures[index].running) == 1u);
        EXPECT(bh_source_active(sources[index], index < 2u ? 1u : 0u) == 1u);
    }
    for (uint32_t index = 0; index < SOURCES; ++index) {
        bh_source_close(sources[index]);
        EXPECT(bh_source_active(sources[index], 1u) == 0u && bh_source_starting(sources[index]) == 0u);
    }
    bh_shutdown();
    for (uint32_t index = 0; index < SOURCES; ++index) {
        EXPECT(atomic_load(&captures[index].running) == 0u && atomic_load(&captures[index].changing) == 0u);
        EXPECT(atomic_load(&captures[index].overlaps) == 0u);
        EXPECT(atomic_load(&captures[index].starts) + 1u == atomic_load(&captures[index].stops));
    }
}

static uint32_t harness_source_failures(uint64_t source) {
    BhEvent events[BH_EVENT_RING_CAP];
    uint64_t count = bh_events_poll(events, BH_EVENT_RING_CAP);
    uint32_t failures = 0u;
    for (uint64_t index = 0; index < count; ++index) {
        if (events[index].kind == BH_EV_SOURCE_STATE && events[index].subject == source) {
            EXPECT(events[index].code == (uint32_t)SCStreamErrorFailedToStart);
            failures += 1u;
        }
    }
    return failures;
}

static void harness_check_capture_switch_failure(void) {
    static HarnessCapture capture = {.change_us = 5000u};
    harness_start();
    uint64_t source = harness_open_capture(&capture);
    atomic_store(&capture.failures_left, 1u);
    bh_source_active(source, 0u);
    bh_source_active(source, 1u);
    harness_wait_until_settled(source);
    EXPECT(atomic_load(&capture.starts) == 1u && atomic_load(&capture.running) == 0u);
    EXPECT(harness_source_failures(source) == 1u);
    bh_source_active(source, 0u);
    bh_source_active(source, 1u);
    harness_wait_until_settled(source);
    EXPECT(atomic_load(&capture.starts) == 2u && atomic_load(&capture.running) == 1u);
    EXPECT(harness_source_failures(source) == 0u);
    bh_source_close(source);
    bh_shutdown();
    EXPECT(atomic_load(&capture.running) == 0u);
}

static void harness_check_capture_close(void) {
    enum { CHANGE_US = 300000 };
    static HarnessCapture captures[2] = {{.change_us = CHANGE_US}, {.change_us = CHANGE_US}};
    harness_start();
    for (uint32_t index = 0; index < 2u; ++index) {
        harness_close_promptly(index == 0u ? harness_open_capture(&captures[index]) : harness_open_camera(&captures[index], @"close"));
        EXPECT(atomic_load(&captures[index].running) == 1u);
    }
    bh_shutdown();
    for (uint32_t index = 0; index < 2u; ++index) {
        EXPECT(atomic_load(&captures[index].running) == 0u && atomic_load(&captures[index].stops) == 1u);
    }
}

static void harness_check_camera_reopen(void) {
    static HarnessCapture stopping = {.change_us = 200000u};
    static HarnessCapture dropped = {.change_us = 1000u};
    static HarnessCapture reopened = {.change_us = 1000u};
    harness_start();
    harness_close_promptly(harness_open_camera(&stopping, @"first"));
    harness_close_promptly(harness_open_camera(&dropped, @"first"));
    uint64_t source = harness_open_camera(&reopened, @"first");
    EXPECT(bh_mac_stopping_camera(@"second") == nil);
    while (atomic_load(&reopened.starts) == 0u) {
        EXPECT(bh_source_starting(source) == 1u);
        usleep(500);
    }
    EXPECT(atomic_load(&stopping.running) == 0u && atomic_load(&dropped.starts) == 0u);
    harness_wait_until_settled(source);
    EXPECT(atomic_load(&reopened.running) == 1u);
    bh_shutdown();
    EXPECT(atomic_load(&reopened.running) == 0u);
}

static void harness_check_camera_stuck(void) {
    static HarnessCapture stuck = {.change_us = 1000u, .stuck = 1u};
    static HarnessCapture other = {.change_us = 1000u};
    static HarnessCapture reopened[2] = {{.change_us = 1000u}, {.change_us = 1000u}};
    harness_start();
    harness_close_promptly(harness_open_camera(&stuck, @"first"));
    harness_open_camera(&other, @"second");
    EXPECT(atomic_load(&other.running) == 1u);
    uint64_t began = bh_now_ns();
    uint64_t source = harness_open_camera(&reopened[0], @"first");
    while (atomic_load(&reopened[0].running) == 0u) {
        EXPECT(bh_now_ns() - began < BH_MAC_CAPTURE_TIMEOUT_NS * 3u / 2u);
        usleep(1000);
    }
    EXPECT(bh_now_ns() - began > BH_MAC_CAPTURE_TIMEOUT_NS / 2u);
    harness_close_promptly(source);
    while (atomic_load(&reopened[0].running) != 0u || bh_mac_stopping_camera(@"first") != nil) {
        EXPECT(bh_now_ns() - began < BH_MAC_CAPTURE_TIMEOUT_NS * 3u / 2u);
        usleep(1000);
    }
    harness_open_camera(&reopened[1], @"first");
    EXPECT(atomic_load(&reopened[1].running) == 1u);
}

static CMSampleBufferRef harness_screen_sample(void) {
    CVPixelBufferRef pixels = NULL;
    NSDictionary *attributes = @{(__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{}};
    EXPECT(CVPixelBufferCreate(NULL, 16u, 16u, kCVPixelFormatType_32BGRA, (__bridge CFDictionaryRef)attributes, &pixels) == kCVReturnSuccess);
    CMVideoFormatDescriptionRef format = NULL;
    EXPECT(CMVideoFormatDescriptionCreateForImageBuffer(NULL, pixels, &format) == noErr);
    CMSampleTimingInfo timing = {kCMTimeInvalid, CMTimeMake(1, 1), kCMTimeInvalid};
    CMSampleBufferRef sample = NULL;
    EXPECT(CMSampleBufferCreateReadyWithImageBuffer(NULL, pixels, format, &timing, &sample) == noErr);
    NSArray *attachments = (__bridge NSArray *)CMSampleBufferGetSampleAttachmentsArray(sample, true);
    ((NSMutableDictionary *)attachments.firstObject)[SCStreamFrameInfoStatus] = @(SCFrameStatusComplete);
    CFRelease(format);
    CVPixelBufferRelease(pixels);
    return sample;
}

static void harness_check_capture_reopen(void) {
    static HarnessCapture captures[2] = {{.change_us = 200000u}, {.change_us = 1000u}};
    harness_start();
    BhMacScreenStream *screens[2];
    BhMacSource *sources[2];
    for (uint32_t index = 0; index < 2u; ++index) {
        uint64_t handle = harness_open_capture(&captures[index]);
        sources[index] = bh_mac_source_find(handle);
        screens[index] = [[BhMacScreenStream alloc] init];
        screens[index]->source = sources[index];
        if (index == 0u) {
            harness_close_promptly(handle);
        }
    }
    EXPECT(atomic_load(&captures[0].running) == 1u && atomic_load(&captures[1].running) == 1u);
    EXPECT(sources[0]->slot == sources[1]->slot);
    CMSampleBufferRef sample = harness_screen_sample();
    BhSourceFrame frames[BH_MAX_SOURCES];
    SCStream *stream = nil;
    [screens[0] stream:stream didOutputSampleBuffer:sample ofType:SCStreamOutputTypeScreen];
    EXPECT(bh_sources_latch(frames, BH_MAX_SOURCES) == 0u);
    [screens[1] stream:stream didOutputSampleBuffer:sample ofType:SCStreamOutputTypeScreen];
    EXPECT(bh_sources_latch(frames, BH_MAX_SOURCES) == 1u && frames[0].source == sources[1]->handle);
    CFRelease(sample);
    bh_shutdown();
}

static void harness_check_capture_switch_stuck(void) {
    enum { SOURCES = 4 };
    static HarnessCapture captures[SOURCES];
    uint64_t sources[SOURCES];
    harness_start();
    for (uint32_t index = 0; index < SOURCES; ++index) {
        sources[index] = harness_open_capture(&captures[index]);
        bh_source_active(sources[index], 0u);
        usleep(20000);
        EXPECT(atomic_load(&captures[index].running) == 0u);
        atomic_store(&captures[index].stuck, 1u);
        bh_source_active(sources[index], 1u);
        EXPECT(bh_source_starting(sources[index]) == 1u);
    }
    uint64_t began = bh_now_ns();
    bh_shutdown();
    uint64_t waited = bh_now_ns() - began;
    EXPECT(waited > BH_MAC_CAPTURE_TIMEOUT_NS / 2u && waited < BH_MAC_CAPTURE_TIMEOUT_NS * 3u / 2u);
}

typedef struct HarnessReleaseArg {
    _Atomic uint32_t done;
    uint32_t live;
} HarnessReleaseArg;

static uint32_t harness_count_live(__weak id *items, size_t count) {
    uint32_t live = 0u;
    @autoreleasepool {
        for (size_t index = 0; index < count; ++index) {
            if (items[index] != nil) {
                live += 1u;
            }
        }
    }
    return live;
}

static uint32_t harness_run_on_worker(void *(*entry)(void *)) {
    HarnessReleaseArg arg = {0};
    pthread_t worker;
    EXPECT(pthread_create(&worker, NULL, entry, &arg) == 0);
    while (atomic_load(&arg.done) == 0u) {
        @autoreleasepool {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.005, false);
        }
    }
    EXPECT(pthread_join(worker, NULL) == 0);
    return arg.live;
}

static void *harness_encoder_target_thread(void *context) {
    HarnessReleaseArg *arg = context;
    __weak id encoders[HARNESS_RELEASE_CYCLES];
    for (uint32_t index = 0; index < HARNESS_RELEASE_CYCLES; ++index) {
        uint64_t encoder = harness_encoder(0u, 0u);
        @autoreleasepool {
            encoders[index] = bh_mac_lookup(encoder, BhMacVideoEncoder.class);
        }
        EXPECT(bh_venc_target(encoder) == encoder);
        bh_enc_close(encoder);
    }
    arg->live = harness_count_live(encoders, HARNESS_RELEASE_CYCLES);
    atomic_store(&arg->done, 1u);
    return NULL;
}

static void harness_drain_packets(uint32_t queue, BhPacket *heads, uint8_t *bytes, size_t cap_bytes, uint64_t expected, int64_t base_pts, int64_t step_ns, int64_t forced_kf_index) {
    uint64_t total = 0u;
    while (total < expected) {
        uint64_t got = bh_packets_read(queue, heads, 64u, bytes, cap_bytes);
        if (got == 0u) {
            if (bh_packets_wait(queue, bh_now_ns() + 2u * BH_MAC_NS_PER_SECOND) == 0u) {
                break;
            }
            continue;
        }
        for (uint64_t index = 0u; index < got; ++index) {
            uint64_t frame = total + index;
            EXPECT(heads[index].pts_ns == base_pts + (int64_t)frame * step_ns);
            if (forced_kf_index >= 0 && (int64_t)frame == forced_kf_index) {
                EXPECT((heads[index].flags & BH_MAC_PACKET_KEYFRAME) != 0u);
            }
        }
        total += got;
    }
    EXPECT(total == expected);
}

static uint32_t harness_surface_checksum(CVPixelBufferRef buffer) {
    uint32_t sum = 2166136261u;
    CVPixelBufferLockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
    for (size_t plane = 0u; plane < CVPixelBufferGetPlaneCount(buffer); ++plane) {
        const uint8_t *base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane);
        size_t stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane);
        size_t width = CVPixelBufferGetWidthOfPlane(buffer, plane);
        size_t height = CVPixelBufferGetHeightOfPlane(buffer, plane);
        for (size_t row = 0u; row < height; ++row) {
            for (size_t col = 0u; col < width; col += 8u) {
                sum = (sum ^ base[row * stride + col]) * 16777619u;
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
    return sum;
}

static void harness_check_reuse_converted_frame(void) {
    harness_start();
    id<MTLCommandBuffer> sample = [[bh_mac_device() newCommandQueue] commandBuffer];
    Method compute = class_getInstanceMethod(object_getClass(sample), @selector(computeCommandEncoder));
    EXPECT(compute != NULL);
    g_compute_encoder = method_setImplementation(compute, (IMP)harness_compute_encoder);

    BhTargetDesc canvas_desc = {.kind = BH_TARGET_CANVAS, .w = 640u, .h = 360u};
    uint64_t canvas_a = bh_gfx_target(&canvas_desc);
    uint64_t canvas_b = bh_gfx_target(&canvas_desc);
    uint64_t red = harness_image(210u, 40u, 30u);
    uint64_t blue = harness_image(30u, 90u, 220u);
    BhVideoEncDesc file_desc = {.codec = BH_CODEC_H264, .backend = BH_BACKEND_VIDEOTOOLBOX, .w = 640u, .h = 360u,
                                .fps_num = 60u, .fps_den = 1u, .bitrate_kbps = 4000u, .keyint_frames = 120u,
                                .flags = BH_VENC_NO_LOW_LATENCY, .queue = 0u};
    BhVideoEncDesc live_desc = file_desc;
    live_desc.flags = 0u;
    live_desc.queue = 1u;
    uint64_t encoder = bh_venc_open(&file_desc);
    EXPECT(encoder != 0u);
    BhMacVideoEncoder *enc_obj = bh_mac_lookup(encoder, BhMacVideoEncoder.class);
    EXPECT(enc_obj != nil);

    BhGfxStats before;
    EXPECT(bh_gfx_stats(&before) == 1u);
    int64_t base_pts = 1000000000LL;
    int64_t step_ns = 16666667LL;
    BhDrawItem initial[2] = {harness_quad(red, 10.0f), harness_quad(canvas_a, 1.0f)};
    BhTargetPass draw_a = {.target = canvas_a, .item_count = 1u, .load = 1u};
    BhTargetPass encode_a = {.target = encoder, .pts_ns = (uint64_t)base_pts, .first_item = 1u, .item_count = 1u,
                             .load = 1u, .convert = BH_CONVERT_NV12, .flags = BH_PASS_ENCODE};
    BhTargetPass first_passes[2] = {draw_a, encode_a};
    EXPECT(harness_conversions(first_passes, 2u, initial, 2u) == 1u);

    BhTargetPass encode_only = {.target = encoder, .first_item = 1u, .item_count = 1u, .load = 1u,
                                .convert = BH_CONVERT_NV12, .flags = BH_PASS_ENCODE};
    uint32_t saved_surface = 0u;
    uint32_t saved_checksum = 0u;
    uint32_t convert_sum = 0u;
    for (uint32_t frame = 1u; frame <= 90u; ++frame) {
        encode_only.pts_ns = (uint64_t)(base_pts + (int64_t)frame * step_ns);
        encode_only.flags = frame == 45u ? (BH_PASS_ENCODE | BH_PASS_KEYFRAME) : BH_PASS_ENCODE;
        convert_sum += harness_conversions(&encode_only, 1u, initial, 2u);
        if (frame == 1u) {
            EXPECT(enc_obj->lastConverted != nil);
            EXPECT(dispatch_group_wait(enc_obj->lastConverted->ready, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) == 0);
            CVPixelBufferRef buf = enc_obj->lastConverted->pixelBuffer;
            saved_surface = IOSurfaceGetID(CVPixelBufferGetIOSurface(buf));
            saved_checksum = harness_surface_checksum(buf);
        }
        if (frame % 15u == 0u) {
            EXPECT(bh_venc_control(encoder, BH_MAC_VENC_FLUSH, 0u) == 1u);
        }
    }
    EXPECT(convert_sum == 0u);
    CVPixelBufferRef after_buf = enc_obj->lastConverted->pixelBuffer;
    EXPECT(IOSurfaceGetID(CVPixelBufferGetIOSurface(after_buf)) == saved_surface);
    EXPECT(harness_surface_checksum(after_buf) == saved_checksum);

    uint64_t frame_cursor = 91u;
    BhDrawItem redraw[2] = {harness_quad(blue, 10.0f), harness_quad(canvas_a, 1.0f)};
    encode_a.pts_ns = (uint64_t)(base_pts + (int64_t)frame_cursor++ * step_ns);
    BhTargetPass redraw_passes[2] = {draw_a, encode_a};
    EXPECT(harness_conversions(redraw_passes, 2u, redraw, 2u) == 1u);
    encode_only.pts_ns = (uint64_t)(base_pts + (int64_t)frame_cursor++ * step_ns);
    encode_only.flags = BH_PASS_ENCODE;
    EXPECT(harness_conversions(&encode_only, 1u, redraw, 2u) == 0u);

    BhDrawItem swap_canvas[2] = {harness_quad(red, 10.0f), harness_quad(canvas_b, 1.0f)};
    BhTargetPass draw_b = {.target = canvas_b, .item_count = 1u, .load = 1u};
    encode_a.pts_ns = (uint64_t)(base_pts + (int64_t)frame_cursor++ * step_ns);
    BhTargetPass swap_passes[2] = {draw_b, encode_a};
    EXPECT(harness_conversions(swap_passes, 2u, swap_canvas, 2u) == 1u);

    encode_only.pts_ns = (uint64_t)(base_pts + (int64_t)frame_cursor++ * step_ns);
    encode_only.convert = BH_CONVERT_I420;
    EXPECT(harness_conversions(&encode_only, 1u, swap_canvas, 2u) == 1u);

    encode_only.pts_ns = (uint64_t)(base_pts + (int64_t)frame_cursor++ * step_ns);
    encode_only.convert = BH_CONVERT_NV12;
    EXPECT(harness_conversions(&encode_only, 1u, swap_canvas, 2u) == 1u);

    swap_canvas[1].sampler = 0u;
    encode_only.pts_ns = (uint64_t)(base_pts + (int64_t)frame_cursor++ * step_ns);
    EXPECT(harness_conversions(&encode_only, 1u, swap_canvas, 2u) == 1u);

    BhMacTexture *canvas_b_tex = bh_mac_lookup(canvas_b, BhMacTexture.class);
    canvas_b_tex->flippedVertically = YES;
    encode_only.pts_ns = (uint64_t)(base_pts + (int64_t)frame_cursor++ * step_ns);
    EXPECT(harness_conversions(&encode_only, 1u, swap_canvas, 2u) == 1u);
    canvas_b_tex->flippedVertically = NO;
    encode_only.pts_ns = (uint64_t)(base_pts + (int64_t)frame_cursor++ * step_ns);
    EXPECT(harness_conversions(&encode_only, 1u, swap_canvas, 2u) == 1u);
    bh_mac_sleep_until(bh_now_ns() + (uint64_t)step_ns);

    CVPixelBufferRef backing = bh_mac_new_bgra_buffer(64u, 64u);
    BhMacFrame *frame_a = bh_mac_frame_create(backing);
    frame_a->sequence = 1u;
    bh_mac_texture_set_frame(canvas_b_tex, frame_a);
    encode_only.pts_ns = (uint64_t)(base_pts + (int64_t)frame_cursor++ * step_ns);
    EXPECT(harness_conversions(&encode_only, 1u, swap_canvas, 2u) == 1u);
    uint64_t version_before_swap = atomic_load_explicit(&canvas_b_tex->contentVersion, memory_order_acquire);
    BhMacFrame *frame_same_seq = bh_mac_frame_create(backing);
    frame_same_seq->sequence = 1u;
    bh_mac_texture_set_frame(canvas_b_tex, frame_same_seq);
    EXPECT(atomic_load_explicit(&canvas_b_tex->contentVersion, memory_order_acquire) == version_before_swap + 1u);
    encode_only.pts_ns = (uint64_t)(base_pts + (int64_t)frame_cursor++ * step_ns);
    EXPECT(harness_conversions(&encode_only, 1u, swap_canvas, 2u) == 1u);
    BhMacFrame *frame_b = bh_mac_frame_create(backing);
    frame_b->sequence = 2u;
    bh_mac_texture_set_frame(canvas_b_tex, frame_b);
    encode_only.pts_ns = (uint64_t)(base_pts + (int64_t)frame_cursor++ * step_ns);
    EXPECT(harness_conversions(&encode_only, 1u, swap_canvas, 2u) == 1u);
    bh_mac_texture_set_frame(canvas_b_tex, nil);
    CVPixelBufferRelease(backing);
    encode_only.pts_ns = (uint64_t)(base_pts + (int64_t)frame_cursor++ * step_ns);
    EXPECT(harness_conversions(&encode_only, 1u, swap_canvas, 2u) == 1u);

    canvas_b_tex->premultiplied = NO;
    encode_only.pts_ns = (uint64_t)(base_pts + (int64_t)frame_cursor++ * step_ns);
    EXPECT(harness_conversions(&encode_only, 1u, swap_canvas, 2u) == 1u);
    EXPECT(enc_obj->lastConverted == nil);
    canvas_b_tex->premultiplied = YES;
    encode_only.pts_ns = (uint64_t)(base_pts + (int64_t)frame_cursor++ * step_ns);
    EXPECT(harness_conversions(&encode_only, 1u, swap_canvas, 2u) == 1u);
    bh_mac_sleep_until(bh_now_ns() + (uint64_t)step_ns);

    BhTargetDesc small_desc = {.kind = BH_TARGET_CANVAS, .w = 320u, .h = 180u};
    uint64_t small_canvas = bh_gfx_target(&small_desc);
    BhDrawItem small_draw[2] = {harness_quad(red, 5.0f), harness_quad(small_canvas, 2.0f)};
    BhTargetPass draw_small = {.target = small_canvas, .item_count = 1u, .load = 1u};
    encode_a.pts_ns = (uint64_t)(base_pts + (int64_t)frame_cursor++ * step_ns);
    BhTargetPass small_passes[2] = {draw_small, encode_a};
    EXPECT(harness_conversions(small_passes, 2u, small_draw, 2u) == 1u);

    EXPECT(dispatch_group_wait(enc_obj->lastConverted->ready, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) == 0);
    atomic_store_explicit(&enc_obj->lastConverted->state, BH_MAC_CONVERT_FAILED, memory_order_release);
    encode_only.pts_ns = (uint64_t)(base_pts + (int64_t)frame_cursor++ * step_ns);
    encode_only.flags = BH_PASS_ENCODE;
    EXPECT(harness_conversions(&encode_only, 1u, small_draw, 2u) == 1u);

    swap_canvas[1].sampler = 1u;
    encode_a.pts_ns = (uint64_t)(base_pts + (int64_t)frame_cursor++ * step_ns);
    swap_passes[1] = encode_a;
    EXPECT(harness_conversions(swap_passes, 2u, swap_canvas, 2u) == 1u);

    uint64_t live = bh_venc_open(&live_desc);
    EXPECT(live != 0u);
    BhTargetPass joined[2] = {
        {.target = encoder, .pts_ns = (uint64_t)(base_pts + (int64_t)frame_cursor * step_ns), .first_item = 1u,
         .item_count = 1u, .load = 1u, .convert = BH_CONVERT_NV12, .flags = BH_PASS_ENCODE},
        {.target = live, .pts_ns = (uint64_t)(base_pts + (int64_t)frame_cursor * step_ns), .first_item = 1u,
         .item_count = 1u, .load = 1u, .convert = BH_CONVERT_NV12, .flags = BH_PASS_ENCODE}
    };
    EXPECT(harness_conversions(joined, 2u, swap_canvas, 2u) == 1u);
    frame_cursor += 1u;
    joined[0].pts_ns = (uint64_t)(base_pts + (int64_t)frame_cursor * step_ns);
    joined[1].pts_ns = (uint64_t)(base_pts + (int64_t)frame_cursor * step_ns);
    EXPECT(harness_conversions(joined, 2u, swap_canvas, 2u) == 0u);
    frame_cursor += 1u;

    for (uint32_t moving = 0u; moving < 60u; ++moving) {
        BhDrawItem anim[2] = {harness_quad(moving % 2u == 0u ? red : blue, 10.0f), harness_quad(canvas_b, 1.0f)};
        BhTargetPass move_passes[2] = {
            draw_b,
            {.target = encoder, .pts_ns = (uint64_t)(base_pts + (int64_t)frame_cursor++ * step_ns), .first_item = 1u,
             .item_count = 1u, .load = 1u, .convert = BH_CONVERT_NV12, .flags = BH_PASS_ENCODE}
        };
        EXPECT(harness_conversions(move_passes, 2u, anim, 2u) == 1u);
        bh_mac_sleep_until(bh_now_ns() + (uint64_t)step_ns);
    }

    uint32_t final_still = 0u;
    for (uint32_t settle = 0u; settle < 30u; ++settle) {
        encode_only.pts_ns = (uint64_t)(base_pts + (int64_t)frame_cursor++ * step_ns);
        final_still += harness_conversions(&encode_only, 1u, swap_canvas, 2u);
        if (settle % 15u == 14u) {
            EXPECT(bh_venc_control(encoder, BH_MAC_VENC_FLUSH, 0u) == 1u);
        }
    }
    EXPECT(final_still == 0u);

    EXPECT(bh_venc_control(encoder, BH_MAC_VENC_FLUSH, 0u) == 1u);
    EXPECT(bh_venc_control(live, BH_MAC_VENC_FLUSH, 0u) == 1u);
    BhPacket heads[64];
    static uint8_t bytes[4000000];
    harness_drain_packets(0u, heads, bytes, sizeof(bytes), frame_cursor, base_pts, step_ns, 45);
    EXPECT(bh_packets_read(1u, heads, 64u, bytes, sizeof(bytes)) == 2u);

    bh_enc_close(encoder);
    EXPECT(enc_obj->lastConverted == nil);
    BhTargetPass live_only = {.target = live, .pts_ns = (uint64_t)(base_pts + 2000LL * step_ns), .first_item = 1u,
                              .item_count = 1u, .load = 1u, .convert = BH_CONVERT_NV12, .flags = BH_PASS_ENCODE};
    EXPECT(harness_conversions(&live_only, 1u, swap_canvas, 2u) == 1u);
    live_only.pts_ns = (uint64_t)(base_pts + 2001LL * step_ns);
    EXPECT(harness_conversions(&live_only, 1u, swap_canvas, 2u) == 0u);
    bh_enc_close(live);

    BhGfxStats after;
    EXPECT(bh_gfx_stats(&after) == 1u && after.skipped == before.skipped && after.readback_bytes == 0u);
    bh_shutdown();
}

static void harness_check_encoder_low_latency(void) {
    harness_start();
    BhVideoEncDesc h264_live = {.codec = BH_CODEC_H264, .backend = BH_BACKEND_VIDEOTOOLBOX, .w = 640u, .h = 360u,
                                .fps_num = 60u, .fps_den = 1u, .bitrate_kbps = 6000u, .keyint_frames = 120u,
                                .flags = 0u, .queue = 0u};
    BhVideoEncDesc h264_file = h264_live;
    h264_file.flags = BH_VENC_NO_LOW_LATENCY;
    h264_file.queue = 1u;
    BhVideoEncDesc hevc_live = h264_live;
    hevc_live.codec = BH_CODEC_HEVC;
    hevc_live.queue = 2u;
    BhVideoEncDesc hevc_file = hevc_live;
    hevc_file.flags = BH_VENC_NO_LOW_LATENCY;
    hevc_file.queue = 3u;
    BhVideoEncDesc with_bframes = h264_live;
    with_bframes.bframes = 1u;
    with_bframes.queue = 4u;

    uint64_t live_h264 = bh_venc_open(&h264_live);
    uint64_t file_h264 = bh_venc_open(&h264_file);
    uint64_t live_hevc = bh_venc_open(&hevc_live);
    uint64_t file_hevc = bh_venc_open(&hevc_file);
    uint64_t bframe_h264 = bh_venc_open(&with_bframes);
    EXPECT(live_h264 != 0u && file_h264 != 0u && live_hevc != 0u && file_hevc != 0u && bframe_h264 != 0u);
    EXPECT(((BhMacVideoEncoder *)bh_mac_lookup(live_h264, BhMacVideoEncoder.class))->lowLatency == YES);
    EXPECT(((BhMacVideoEncoder *)bh_mac_lookup(file_h264, BhMacVideoEncoder.class))->lowLatency == NO);
    EXPECT(((BhMacVideoEncoder *)bh_mac_lookup(live_hevc, BhMacVideoEncoder.class))->lowLatency == YES);
    EXPECT(((BhMacVideoEncoder *)bh_mac_lookup(file_hevc, BhMacVideoEncoder.class))->lowLatency == NO);
    EXPECT(((BhMacVideoEncoder *)bh_mac_lookup(bframe_h264, BhMacVideoEncoder.class))->lowLatency == NO);

    uint64_t image = harness_image(64u, 140u, 220u);
    BhDrawItem item = harness_quad(image, 10.0f);
    for (uint32_t frame = 0; frame < 4u; ++frame) {
        BhTargetPass passes[2] = {
            {.target = live_h264, .pts_ns = 1000000u + frame * 16666667u, .first_item = 0u, .item_count = 1u, .load = 1u, .flags = BH_PASS_ENCODE},
            {.target = file_h264, .pts_ns = 1000000u + frame * 16666667u, .first_item = 0u, .item_count = 1u, .load = 1u, .flags = BH_PASS_ENCODE}
        };
        harness_submit(passes, 2u, &item, 1u);
    }
    EXPECT(bh_venc_control(live_h264, BH_MAC_VENC_FLUSH, 0u) == 1u);
    EXPECT(bh_venc_control(file_h264, BH_MAC_VENC_FLUSH, 0u) == 1u);
    BhPacket heads[8];
    static uint8_t bytes[2000000];
    EXPECT(bh_packets_read(0u, heads, 8u, bytes, sizeof(bytes)) == 4u);
    EXPECT(bh_packets_read(1u, heads, 8u, bytes, sizeof(bytes)) == 4u);
    BhGfxStats stats;
    EXPECT(bh_gfx_stats(&stats) == 1u && stats.readback_bytes == 0u);
    bh_enc_close(live_h264);
    bh_enc_close(file_h264);
    bh_enc_close(live_hevc);
    bh_enc_close(file_hevc);
    bh_enc_close(bframe_h264);
    bh_shutdown();
}

static void harness_check_encoder_target_release(void) {
    harness_start();
    EXPECT(harness_run_on_worker(harness_encoder_target_thread) == 0u);
    bh_shutdown();
}

enum { HARNESS_HELD_FRAMES = 30, HARNESS_RESTING_SURFACES = 4, HARNESS_FLUSH_ENCODER = 3 };

static uint32_t harness_count_surfaces(NSArray<NSNumber *> *identifiers) {
    uint32_t count = 0u;
    for (NSNumber *identifier in identifiers) {
        IOSurfaceRef surface = IOSurfaceLookup(identifier.unsignedIntValue);
        if (surface != NULL) {
            CFRelease(surface);
            count += 1u;
        }
    }
    return count;
}

static void harness_encode_frame(uint64_t canvas, uint64_t encoder, uint64_t image, uint64_t frame) {
    BhDrawItem items[2] = {harness_quad(image, 10.0f), harness_quad(canvas, 1.0f)};
    BhTargetPass passes[2] = {
        {.target = canvas, .item_count = 1u, .load = 1u},
        {.target = encoder, .pts_ns = frame * BH_MAC_NS_PER_SECOND / 60u, .first_item = 1u, .item_count = 1u, .load = 1u,
         .flags = BH_PASS_ENCODE}
    };
    harness_submit(passes, 2u, items, 2u);
}

static void harness_check_held_encoder(void) {
    harness_start();
    BhTargetDesc desc = {.kind = BH_TARGET_CANVAS, .w = 640u, .h = 640u};
    uint64_t canvas = bh_gfx_target(&desc);
    uint64_t handle = harness_encoder(0u, 0u);
    uint64_t image = harness_image(20u, 200u, 40u);
    BhGfxStats before = {0};
    BhGfxStats after = {0};
    bh_gfx_stats(&before);
    BhMacVideoEncoder *encoder = bh_mac_lookup(handle, BhMacVideoEncoder.class);
    dispatch_suspend(encoder->encodeQueue);
    uint64_t frame = 0u;
    while (frame < HARNESS_HELD_FRAMES) {
        harness_encode_frame(canvas, handle, image, ++frame);
    }
    NSArray<NSNumber *> *surfaces = encoder->planesBySurface.allKeys;
    EXPECT(surfaces.count == HARNESS_HELD_FRAMES);
    dispatch_resume(encoder->encodeQueue);
    EXPECT(bh_venc_control(handle, HARNESS_FLUSH_ENCODER, 0u) != 0u);
    bh_gfx_stats(&after);
    EXPECT(after.skipped == before.skipped);
    static BhPacket packets[HARNESS_HELD_FRAMES * 2u];
    static uint8_t bytes[4u * 1024u * 1024u];
    EXPECT(bh_packets_read(0u, packets, HARNESS_HELD_FRAMES * 2u, bytes, sizeof(bytes)) == HARNESS_HELD_FRAMES);
    uint64_t deadline = bh_now_ns() + HARNESS_EVENT_TIMEOUT_NS;
    while (harness_count_surfaces(surfaces) > HARNESS_RESTING_SURFACES) {
        EXPECT(bh_now_ns() < deadline);
        harness_encode_frame(canvas, handle, image, ++frame);
        EXPECT(bh_venc_control(handle, HARNESS_FLUSH_ENCODER, 0u) != 0u);
        usleep(16000);
    }
    bh_enc_close(handle);
    bh_shutdown();
}

static uint32_t harness_drain_all_packets(uint32_t queue, uint32_t expected, int timeout_polls) {
    BhPacket heads[64];
    static uint8_t bytes[8u * 1024u * 1024u];
    uint32_t got = 0u;
    for (int attempt = 0; attempt < timeout_polls && got < expected; ++attempt) {
        uint64_t batch = bh_packets_read(queue, heads, 64u, bytes, sizeof(bytes));
        got += (uint32_t)batch;
        if (batch == 0u) {
            bh_packets_wait(queue, bh_now_ns() + 100000000u);
        }
    }
    return got;
}

static void harness_check_reuse_bound(void) {
    harness_start();
    BhTargetDesc desc = {.kind = BH_TARGET_CANVAS, .w = 640u, .h = 640u};
    uint64_t canvas = bh_gfx_target(&desc);
    uint64_t encoder = harness_encoder(0u, 0u);
    BhMacVideoEncoder *video = bh_mac_lookup(encoder, BhMacVideoEncoder.class);
    uint64_t limit = [video mostBuffers];
    uint64_t overflow = 15u;
    uint64_t base_pts = 1000000000u;
    uint64_t step_ns = BH_MAC_NS_PER_SECOND / 60u;
    BhDrawItem items[2] = {harness_quad(harness_image(20u, 200u, 40u), 10.0f), harness_quad(canvas, 1.0f)};
    BhTargetPass initial[2] = {
        {.target = canvas, .item_count = 1u, .load = 1u},
        {.target = encoder, .pts_ns = base_pts, .first_item = 1u, .item_count = 1u, .load = 1u,
         .convert = BH_CONVERT_NV12, .flags = BH_PASS_ENCODE}
    };
    harness_submit(initial, 2u, items, 2u);
    EXPECT(bh_venc_control(encoder, HARNESS_FLUSH_ENCODER, 0u) == 1u);
    EXPECT(harness_drain_all_packets(0u, 1u, 30) == 1u);
    EXPECT(video->lastConverted != nil);
    BhGfxStats before = {0};
    BhGfxStats after = {0};
    EXPECT(bh_gfx_stats(&before) == 1u);
    dispatch_suspend(video->encodeQueue);
    for (uint64_t frame = 1u; frame <= limit + overflow; ++frame) {
        BhTargetPass pass = {.target = encoder, .pts_ns = base_pts + frame * step_ns, .first_item = 1u, .item_count = 1u,
                             .load = 1u, .convert = BH_CONVERT_NV12, .flags = BH_PASS_ENCODE};
        harness_submit(&pass, 1u, items, 2u);
    }
    EXPECT(bh_gfx_stats(&after) == 1u);
    EXPECT(after.skipped - before.skipped == overflow);
    dispatch_resume(video->encodeQueue);
    EXPECT(bh_venc_control(encoder, HARNESS_FLUSH_ENCODER, 0u) == 1u);
    EXPECT(harness_drain_all_packets(0u, (uint32_t)limit, 40) == (uint32_t)limit);
    bh_enc_close(encoder);
    bh_shutdown();
}

static void harness_run_isolation_pair(uint32_t first_flags, uint32_t second_flags, uint32_t queue_base) {
    BhTargetDesc desc = {.kind = BH_TARGET_CANVAS, .w = 640u, .h = 640u};
    uint64_t canvas = bh_gfx_target(&desc);
    uint64_t red = harness_image(220u, 40u, 40u);
    uint64_t blue = harness_image(40u, 60u, 220u);
    BhVideoEncDesc first_desc = {.codec = BH_CODEC_H264, .backend = BH_BACKEND_VIDEOTOOLBOX, .w = 640u, .h = 640u,
                                 .fps_num = 60u, .fps_den = 1u, .bitrate_kbps = 6000u, .keyint_frames = 120u,
                                 .flags = first_flags, .queue = queue_base};
    BhVideoEncDesc second_desc = first_desc;
    second_desc.flags = second_flags;
    second_desc.queue = queue_base + 1u;
    uint64_t fast = bh_venc_open(&first_desc);
    uint64_t slow = bh_venc_open(&second_desc);
    EXPECT(fast != 0u && slow != 0u);
    BhMacVideoEncoder *fast_obj = bh_mac_lookup(fast, BhMacVideoEncoder.class);
    BhMacVideoEncoder *slow_obj = bh_mac_lookup(slow, BhMacVideoEncoder.class);
    uint64_t limit = [slow_obj mostBuffers];
    uint64_t overflow = 25u;
    uint64_t total = limit + overflow;
    uint64_t base_pts = 1000000000u;
    uint64_t step_ns = BH_MAC_NS_PER_SECOND / 60u;
    BhGfxStats before = {0};
    BhGfxStats after = {0};
    EXPECT(bh_gfx_stats(&before) == 1u);
    dispatch_suspend(slow_obj->encodeQueue);
    for (uint64_t frame = 0u; frame < total; ++frame) {
        BhDrawItem items[2] = {harness_quad(frame % 2u == 0u ? red : blue, 10.0f), harness_quad(canvas, 1.0f)};
        BhTargetPass passes[3] = {
            {.target = canvas, .item_count = 1u, .load = 1u},
            {.target = fast, .pts_ns = base_pts + frame * step_ns, .first_item = 1u, .item_count = 1u, .load = 1u,
             .convert = BH_CONVERT_NV12, .flags = BH_PASS_ENCODE},
            {.target = slow, .pts_ns = base_pts + frame * step_ns, .first_item = 1u, .item_count = 1u, .load = 1u,
             .convert = BH_CONVERT_NV12, .flags = BH_PASS_ENCODE}
        };
        harness_submit(passes, 3u, items, 2u);
        EXPECT(bh_venc_control(fast, HARNESS_FLUSH_ENCODER, 0u) == 1u);
        EXPECT(harness_drain_all_packets(queue_base, 1u, 30) == 1u);
    }
    EXPECT(bh_gfx_stats(&after) == 1u);
    EXPECT(after.skipped - before.skipped == overflow);
    dispatch_resume(slow_obj->encodeQueue);
    EXPECT(bh_venc_control(slow, HARNESS_FLUSH_ENCODER, 0u) == 1u);
    EXPECT(harness_drain_all_packets(queue_base + 1u, (uint32_t)limit, 40) == (uint32_t)limit);
    EXPECT(fast_obj != nil && slow_obj != nil);
    bh_enc_close(fast);
    bh_enc_close(slow);
}

static void harness_check_encoder_isolation(void) {
    harness_start();
    harness_run_isolation_pair(0u, BH_VENC_NO_LOW_LATENCY, 0u);
    harness_run_isolation_pair(0u, 0u, 2u);
    bh_shutdown();
}

static void harness_check_shared_pool_release(void) {
    harness_start();
    BhTargetDesc desc = {.kind = BH_TARGET_CANVAS, .w = 640u, .h = 640u};
    uint64_t canvas = bh_gfx_target(&desc);
    uint64_t red = harness_image(220u, 40u, 40u);
    uint64_t blue = harness_image(40u, 60u, 220u);
    BhVideoEncDesc first_desc = {.codec = BH_CODEC_H264, .backend = BH_BACKEND_VIDEOTOOLBOX, .w = 640u, .h = 640u,
                                 .fps_num = 60u, .fps_den = 1u, .bitrate_kbps = 6000u, .keyint_frames = 120u,
                                 .flags = 0u, .queue = 0u};
    BhVideoEncDesc twin_desc = first_desc;
    twin_desc.flags = BH_VENC_NO_LOW_LATENCY;
    twin_desc.queue = 1u;
    uint64_t first = bh_venc_open(&first_desc);
    uint64_t twin = bh_venc_open(&twin_desc);
    EXPECT(first != 0u && twin != 0u);
    BhMacVideoEncoder *first_obj = bh_mac_lookup(first, BhMacVideoEncoder.class);
    BhMacVideoEncoder *twin_obj = bh_mac_lookup(twin, BhMacVideoEncoder.class);
    uint64_t spill = 10u;
    uint64_t base_pts = 1000000000u;
    uint64_t step_ns = BH_MAC_NS_PER_SECOND / 60u;
    dispatch_suspend(twin_obj->encodeQueue);
    uint64_t frame = 0u;
    while (frame < HARNESS_HELD_FRAMES) {
        BhDrawItem items[2] = {harness_quad(frame % 2u == 0u ? red : blue, 10.0f), harness_quad(canvas, 1.0f)};
        BhTargetPass passes[3] = {
            {.target = canvas, .item_count = 1u, .load = 1u},
            {.target = first, .pts_ns = base_pts + frame * step_ns, .first_item = 1u, .item_count = 1u, .load = 1u,
             .convert = BH_CONVERT_NV12, .flags = BH_PASS_ENCODE},
            {.target = twin, .pts_ns = base_pts + frame * step_ns, .first_item = 1u, .item_count = 1u, .load = 1u,
             .convert = BH_CONVERT_NV12, .flags = BH_PASS_ENCODE}
        };
        harness_submit(passes, 3u, items, 2u);
        EXPECT(bh_venc_control(first, HARNESS_FLUSH_ENCODER, 0u) == 1u);
        EXPECT(harness_drain_all_packets(0u, 1u, 30) == 1u);
        frame += 1u;
    }
    NSArray<NSNumber *> *shared_surfaces = first_obj->planesBySurface.allKeys;
    EXPECT(shared_surfaces.count == HARNESS_HELD_FRAMES);
    EXPECT(harness_count_surfaces(shared_surfaces) == HARNESS_HELD_FRAMES);
    dispatch_suspend(first_obj->encodeQueue);
    while (frame < HARNESS_HELD_FRAMES + spill) {
        BhDrawItem items[2] = {harness_quad(frame % 2u == 0u ? red : blue, 10.0f), harness_quad(canvas, 1.0f)};
        BhTargetPass passes[3] = {
            {.target = canvas, .item_count = 1u, .load = 1u},
            {.target = first, .pts_ns = base_pts + frame * step_ns, .first_item = 1u, .item_count = 1u, .load = 1u,
             .convert = BH_CONVERT_NV12, .flags = BH_PASS_ENCODE},
            {.target = twin, .pts_ns = base_pts + frame * step_ns, .first_item = 1u, .item_count = 1u, .load = 1u,
             .convert = BH_CONVERT_NV12, .flags = BH_PASS_ENCODE}
        };
        harness_submit(passes, 3u, items, 2u);
        frame += 1u;
    }
    NSSet<NSNumber *> *shared_set = [NSSet setWithArray:shared_surfaces];
    NSMutableArray<NSNumber *> *private_surfaces = [NSMutableArray array];
    for (NSNumber *key in first_obj->planesBySurface.allKeys) {
        if (![shared_set containsObject:key]) {
            [private_surfaces addObject:key];
        }
    }
    EXPECT(first_obj->planesBySurface.count == HARNESS_HELD_FRAMES + spill);
    EXPECT(private_surfaces.count == spill);
    dispatch_resume(first_obj->encodeQueue);
    dispatch_resume(twin_obj->encodeQueue);
    EXPECT(bh_venc_control(first, HARNESS_FLUSH_ENCODER, 0u) == 1u);
    EXPECT(bh_venc_control(twin, HARNESS_FLUSH_ENCODER, 0u) == 1u);
    EXPECT(harness_drain_all_packets(0u, (uint32_t)spill, 40) == (uint32_t)spill);
    EXPECT(harness_drain_all_packets(1u, HARNESS_HELD_FRAMES, 40) == HARNESS_HELD_FRAMES);
    BhDrawItem still_items[2] = {harness_quad(red, 10.0f), harness_quad(canvas, 1.0f)};
    BhTargetPass redraw[3] = {
        {.target = canvas, .item_count = 1u, .load = 1u},
        {.target = first, .pts_ns = base_pts + frame * step_ns, .first_item = 1u, .item_count = 1u, .load = 1u,
         .convert = BH_CONVERT_NV12, .flags = BH_PASS_ENCODE},
        {.target = twin, .pts_ns = base_pts + frame * step_ns, .first_item = 1u, .item_count = 1u, .load = 1u,
         .convert = BH_CONVERT_NV12, .flags = BH_PASS_ENCODE}
    };
    harness_submit(redraw, 3u, still_items, 2u);
    frame += 1u;
    BhPacket heads[64];
    static uint8_t bytes[4u * 1024u * 1024u];
    uint64_t deadline = bh_now_ns() + HARNESS_EVENT_TIMEOUT_NS;
    while (harness_count_surfaces(shared_surfaces) > HARNESS_RESTING_SURFACES
           || harness_count_surfaces(private_surfaces) > HARNESS_RESTING_SURFACES) {
        EXPECT(bh_now_ns() < deadline);
        BhTargetPass still_passes[2] = {
            {.target = first, .pts_ns = base_pts + frame * step_ns, .first_item = 1u, .item_count = 1u, .load = 1u,
             .convert = BH_CONVERT_NV12, .flags = BH_PASS_ENCODE},
            {.target = twin, .pts_ns = base_pts + frame * step_ns, .first_item = 1u, .item_count = 1u, .load = 1u,
             .convert = BH_CONVERT_NV12, .flags = BH_PASS_ENCODE}
        };
        harness_submit(still_passes, 2u, still_items, 2u);
        frame += 1u;
        if (frame % 10u == 0u) {
            EXPECT(bh_venc_control(first, HARNESS_FLUSH_ENCODER, 0u) == 1u);
            EXPECT(bh_venc_control(twin, HARNESS_FLUSH_ENCODER, 0u) == 1u);
        }
        bh_packets_read(0u, heads, 64u, bytes, sizeof(bytes));
        bh_packets_read(1u, heads, 64u, bytes, sizeof(bytes));
        usleep(16000);
    }
    bh_enc_close(first);
    bh_enc_close(twin);
    bh_shutdown();
}

static void *harness_preview_place_thread(void *context) {
    HarnessReleaseArg *arg = context;
    __weak id previews[HARNESS_RELEASE_CYCLES];
    BhRect rect = {.w = HARNESS_EDGE, .h = HARNESS_EDGE};
    for (uint32_t index = 0; index < HARNESS_RELEASE_CYCLES; ++index) {
        uint64_t preview = bh_preview_open(0u, &rect);
        EXPECT(preview != 0u);
        @autoreleasepool {
            previews[index] = bh_mac_lookup(preview, BhMacPreview.class);
        }
        EXPECT(bh_preview_place(preview, &rect, 1u) == 1u);
        EXPECT(bh_preview_seen(preview) == 1u);
        bh_preview_close(preview);
    }
    arg->live = harness_count_live(previews, HARNESS_RELEASE_CYCLES);
    atomic_store(&arg->done, 1u);
    return NULL;
}

static void harness_check_preview_place_release(void) {
    harness_start();
    EXPECT(harness_run_on_worker(harness_preview_place_thread) == 0u);
    bh_shutdown();
}

typedef struct HarnessScreen {
    BhMacScreenStream *stream;
    uint64_t source;
    uint64_t fed;
} HarnessScreen;

enum { HARNESS_SCREEN_WIDTH = 253, HARNESS_SCREEN_HEIGHT = 131 };

static double g_shipped_compare_seconds;
static dispatch_group_t g_stops_allowed;

static HarnessScreen harness_add_screen(void) {
    BhMacSource *source = bh_mac_source_create(BH_SRC_DISPLAY);
    EXPECT(source != nil);
    BhMacScreenStream *stream = [[BhMacScreenStream alloc] init];
    stream->source = source;
    stream->sourceHandle = source->handle;
    stream->repeats = [[BhMacRepeatFilter alloc] init];
    EXPECT(bh_mac_install_switch(source, dispatch_group_create(), nil, ^(BOOL active, void (^finished)(NSError *)) {
        [stream changeCapture:active finished:finished];
        if (active || g_stops_allowed == nil) {
            finished(nil);
            return;
        }
        dispatch_group_notify(g_stops_allowed, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            finished(nil);
        });
    }));
    return (HarnessScreen){.stream = stream, .source = source->handle};
}

static HarnessScreen harness_open_screen(void) {
    harness_start();
    EXPECT(bh_mac_compare_start());
    g_shipped_compare_seconds = g_compare_timeout_seconds;
    g_compare_timeout_seconds = HARNESS_EVENT_TIMEOUT_NS / 1e9;
    return harness_add_screen();
}

static CVPixelBufferRef harness_picture(size_t width, size_t height, OSType format) CF_RETURNS_RETAINED {
    NSDictionary *attributes = @{(__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{}};
    CVPixelBufferRef buffer = NULL;
    EXPECT(CVPixelBufferCreate(NULL, width, height, format, (__bridge CFDictionaryRef)attributes, &buffer) == kCVReturnSuccess);
    CVPixelBufferLockBaseAddress(buffer, 0);
    size_t planes = MAX(CVPixelBufferGetPlaneCount(buffer), 1u);
    for (size_t plane = 0; plane < planes; ++plane) {
        bool planar = CVPixelBufferIsPlanar(buffer);
        uint8_t *bytes = planar ? CVPixelBufferGetBaseAddressOfPlane(buffer, plane) : CVPixelBufferGetBaseAddress(buffer);
        size_t stride = planar ? CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) : CVPixelBufferGetBytesPerRow(buffer);
        size_t rows = planar ? CVPixelBufferGetHeightOfPlane(buffer, plane) : height;
        for (size_t offset = 0; offset < stride * rows; ++offset) {
            bytes[offset] = (uint8_t)(offset % stride * 7u + offset / stride * 13u);
        }
    }
    CVPixelBufferUnlockBaseAddress(buffer, 0);
    return buffer;
}

static CVPixelBufferRef harness_screen_picture(void) CF_RETURNS_RETAINED {
    return harness_picture(HARNESS_SCREEN_WIDTH, HARNESS_SCREEN_HEIGHT, kCVPixelFormatType_32BGRA);
}

static CVPixelBufferRef harness_changed_picture(size_t column, size_t row, size_t channel, uint8_t bits) CF_RETURNS_RETAINED {
    CVPixelBufferRef buffer = harness_screen_picture();
    CVPixelBufferLockBaseAddress(buffer, 0);
    uint8_t *bytes = CVPixelBufferGetBaseAddress(buffer);
    bytes[row * CVPixelBufferGetBytesPerRow(buffer) + column * 4u + channel] ^= bits;
    CVPixelBufferUnlockBaseAddress(buffer, 0);
    return buffer;
}

static BhSourceFrame harness_latched(uint64_t source) {
    BhSourceFrame frames[BH_MAX_SOURCES];
    uint64_t count = MIN(bh_sources_latch(frames, BH_MAX_SOURCES), BH_MAX_SOURCES);
    for (uint64_t index = 0; index < count; ++index) {
        if (frames[index].source == source) {
            return frames[index];
        }
    }
    return (BhSourceFrame){0};
}

#define HARNESS_CLIP_FRAMES 30u
#define HARNESS_CODED_EDGE 256
#define HARNESS_CLIP_FPS 30
#define HARNESS_FRAMES_BEFORE_SOUND 20u

static IMP g_copy_sample;
static dispatch_group_t g_samples_held;
static Class g_held_output;
static _Atomic uint32_t g_held_reads;
static _Atomic uint32_t g_free_reads;

static void harness_hold_read(id reader) {
    if (![reader isKindOfClass:g_held_output]) {
        return;
    }
    if (atomic_load(&g_free_reads) > 0u) {
        atomic_fetch_sub(&g_free_reads, 1u);
        return;
    }
    atomic_fetch_add(&g_held_reads, 1u);
    dispatch_group_wait(g_samples_held, DISPATCH_TIME_FOREVER);
}

static CMSampleBufferRef harness_create_sample(id generator, SEL selector, id request, NSError **error) CF_RETURNS_RETAINED {
    harness_hold_read(generator);
    return ((CMSampleBufferRef (*)(id, SEL, id, NSError **))g_copy_sample)(generator, selector, request, error);
}

static CMSampleBufferRef harness_copy_sample(id output, SEL selector) CF_RETURNS_RETAINED {
    harness_hold_read(output);
    return ((CMSampleBufferRef (*)(id, SEL))g_copy_sample)(output, selector);
}

static CMSampleBufferRef harness_silence(uint32_t frames) CF_RETURNS_RETAINED {
    AudioStreamBasicDescription layout = {
        .mSampleRate = HARNESS_RATE, .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
        .mBytesPerPacket = 2u, .mFramesPerPacket = 1u, .mBytesPerFrame = 2u, .mChannelsPerFrame = 1u, .mBitsPerChannel = 16u
    };
    CMFormatDescriptionRef format = NULL;
    EXPECT(CMAudioFormatDescriptionCreate(NULL, &layout, 0, NULL, 0, NULL, NULL, &format) == noErr);
    CMBlockBufferRef block = NULL;
    EXPECT(CMBlockBufferCreateWithMemoryBlock(NULL, NULL, frames * 2u, NULL, NULL, 0, frames * 2u, kCMBlockBufferAssureMemoryNowFlag, &block) == noErr);
    EXPECT(CMBlockBufferFillDataBytes(0, block, 0, frames * 2u) == noErr);
    CMSampleBufferRef sample = NULL;
    EXPECT(CMAudioSampleBufferCreateReadyWithPacketDescriptions(NULL, block, format, frames, kCMTimeZero, NULL, &sample) == noErr);
    CFRelease(block);
    CFRelease(format);
    return sample;
}

static void harness_append(AVAssetWriterInput *input, CMSampleBufferRef CF_CONSUMED sample) {
    uint64_t deadline = bh_now_ns() + HARNESS_EVENT_TIMEOUT_NS;
    while (!input.readyForMoreMediaData) {
        EXPECT(bh_now_ns() < deadline);
        usleep(500);
    }
    EXPECT([input appendSampleBuffer:sample]);
    CFRelease(sample);
}

static CMSampleBufferRef harness_clip_picture(uint32_t frame) CF_RETURNS_RETAINED {
    CVPixelBufferRef picture = harness_picture(HARNESS_EDGE, HARNESS_EDGE, kCVPixelFormatType_32BGRA);
    CMVideoFormatDescriptionRef format = NULL;
    EXPECT(CMVideoFormatDescriptionCreateForImageBuffer(NULL, picture, &format) == noErr);
    CMSampleTimingInfo timing = {CMTimeMake(1, HARNESS_CLIP_FPS), CMTimeMake(frame, HARNESS_CLIP_FPS), kCMTimeInvalid};
    CMSampleBufferRef sample = NULL;
    EXPECT(CMSampleBufferCreateReadyWithImageBuffer(NULL, picture, format, &timing, &sample) == noErr);
    CFRelease(format);
    CVPixelBufferRelease(picture);
    return sample;
}

static NSString *harness_clip_of(NSDictionary *video_settings) {
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    path = [path stringByAppendingPathExtension:@"mov"];
    AVAssetWriter *writer = [AVAssetWriter assetWriterWithURL:[NSURL fileURLWithPath:path] fileType:AVFileTypeQuickTimeMovie error:NULL];
    CMSampleBufferRef first = harness_clip_picture(0u);
    AVAssetWriterInput *video = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo
                                                                 outputSettings:video_settings
                                                               sourceFormatHint:CMSampleBufferGetFormatDescription(first)];
    CFRelease(first);
    CMSampleBufferRef silence = harness_silence(HARNESS_RATE * HARNESS_CLIP_FRAMES / HARNESS_CLIP_FPS);
    AVAssetWriterInput *sound = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio
                                                                 outputSettings:nil
                                                               sourceFormatHint:CMSampleBufferGetFormatDescription(silence)];
    [writer addInput:video];
    [writer addInput:sound];
    EXPECT([writer startWriting]);
    [writer startSessionAtSourceTime:kCMTimeZero];
    harness_append(sound, silence);
    [sound markAsFinished];
    for (uint32_t frame = 0u; frame < HARNESS_CLIP_FRAMES; ++frame) {
        harness_append(video, harness_clip_picture(frame));
    }
    [video markAsFinished];
    dispatch_semaphore_t written = dispatch_semaphore_create(0);
    [writer finishWritingWithCompletionHandler:^{
        dispatch_semaphore_signal(written);
    }];
    EXPECT(dispatch_semaphore_wait(written, dispatch_time(DISPATCH_TIME_NOW, (int64_t)HARNESS_EVENT_TIMEOUT_NS)) == 0);
    EXPECT(writer.status == AVAssetWriterStatusCompleted);
    return path;
}

static NSString *harness_clip(void) {
    return harness_clip_of(nil);
}

static AVSampleCursor *harness_first_sample(NSString *path) {
    AVURLAsset *asset = [AVURLAsset assetWithURL:[NSURL fileURLWithPath:path]];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    AVAssetTrack *track = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
#pragma clang diagnostic pop
    return [track makeSampleCursorAtFirstSampleInDecodeOrder];
}

static bool harness_is_reordered(NSString *path) {
    AVSampleCursor *cursor = harness_first_sample(path);
    CMTime previous = cursor.presentationTimeStamp;
    while ([cursor stepInDecodeOrderByCount:1] == 1) {
        CMTime shown = cursor.presentationTimeStamp;
        if (CMTimeCompare(shown, previous) < 0) {
            return true;
        }
        previous = shown;
    }
    return false;
}

static NSString *harness_encoded_clip(AVVideoCodecType codec, bool reordered) {
    NSDictionary *settings = @{
        AVVideoCodecKey: codec,
        AVVideoWidthKey: @(HARNESS_CODED_EDGE),
        AVVideoHeightKey: @(HARNESS_CODED_EDGE),
        AVVideoCompressionPropertiesKey: @{AVVideoAllowFrameReorderingKey: @(reordered)}
    };
    AVAssetWriter *writer = [AVAssetWriter assetWriterWithURL:[NSURL fileURLWithPath:@"/dev/null"]
                                                     fileType:AVFileTypeQuickTimeMovie
                                                        error:NULL];
    if (![writer canApplyOutputSettings:settings forMediaType:AVMediaTypeVideo]) {
        fprintf(stderr, "this Mac has no %s encoder, so this check cannot run\n", codec.UTF8String);
        exit(1);
    }
    NSString *path = harness_clip_of(settings);
    EXPECT(harness_is_reordered(path) == reordered);
    return path;
}

static NSString *harness_compressed_clip(void) {
    return harness_encoded_clip(AVVideoCodecTypeH264, false);
}

static void harness_wait_for_picture(uint64_t source, uint64_t sequence) {
    uint64_t deadline = bh_now_ns() + HARNESS_EVENT_TIMEOUT_NS;
    while (harness_latched(source).seq < sequence) {
        EXPECT(bh_now_ns() < deadline);
        usleep(500);
    }
}

static void harness_hold_samples_of(Class output, SEL read, IMP held_read) {
    g_held_output = output;
    g_samples_held = dispatch_group_create();
    dispatch_group_enter(g_samples_held);
    g_copy_sample = method_setImplementation(class_getInstanceMethod(output, read), held_read);
}

static void harness_hold_samples(Class output) {
    harness_hold_samples_of(output, @selector(copyNextSampleBuffer), (IMP)harness_copy_sample);
}

static void harness_expect_clock_after_pictures(NSString *path) {
    NSData *config = [[NSString stringWithFormat:@"path=%@\nloop=1", path] dataUsingEncoding:NSUTF8StringEncoding];
    BhSourceDesc desc = {.kind = BH_SRC_MEDIA};
    uint64_t source = bh_source_open(&desc, config.bytes, config.length);
    uint64_t port = harness_announced_port(source);
    EXPECT(port != 0u);
    uint64_t deadline = bh_now_ns() + HARNESS_EVENT_TIMEOUT_NS;
    while (atomic_load(&g_held_reads) == 0u) {
        EXPECT(bh_now_ns() < deadline);
        usleep(500);
    }
    BhAudioStamp stamp = {0};
    uint64_t silent_until = bh_now_ns() + HARNESS_PROMPT_NS;
    while (bh_now_ns() < silent_until) {
        EXPECT(bh_audio_read(port, g_harness_sound, HARNESS_RING_FRAMES * 2u, &stamp) == 0u);
        usleep(500);
    }
    uint64_t released = bh_now_ns();
    dispatch_group_leave(g_samples_held);
    harness_wait_for_picture(source, 1u);
    BhSourceFrame shown = harness_latched(source);
    EXPECT(shown.pts_ns - (shown.seq - 1u) * BH_MAC_NS_PER_SECOND / HARNESS_CLIP_FPS >= released);
    while (bh_audio_read(port, g_harness_sound, HARNESS_RING_FRAMES * 2u, &stamp) == 0u) {
        EXPECT(bh_now_ns() < deadline);
        usleep(500);
    }
    [NSFileManager.defaultManager removeItemAtPath:path error:nil];
    bh_source_close(source);
    bh_shutdown();
}

static void harness_check_held_picture(void) {
    harness_start();
    NSString *path = harness_clip();
    harness_hold_samples(AVAssetReaderTrackOutput.class);
    harness_expect_clock_after_pictures(path);
}

static void harness_check_held_second_picture(void) {
    harness_start();
    NSString *path = harness_clip();
    atomic_store(&g_free_reads, 1u);
    harness_hold_samples(AVAssetReaderTrackOutput.class);
    harness_expect_clock_after_pictures(path);
}

static void harness_check_held_direct_picture(void) {
    harness_start();
    NSString *path = harness_compressed_clip();
    atomic_store(&g_free_reads, 1u);
    harness_hold_samples_of(AVSampleBufferGenerator.class, @selector(createSampleBufferForRequest:error:), (IMP)harness_create_sample);
    harness_expect_clock_after_pictures(path);
}

static void harness_check_held_sound(void) {
    harness_start();
    NSString *path = harness_clip();
    harness_hold_samples(AVAssetReaderAudioMixOutput.class);
    NSData *config = [[NSString stringWithFormat:@"path=%@\nloop=1", path] dataUsingEncoding:NSUTF8StringEncoding];
    BhSourceDesc desc = {.kind = BH_SRC_MEDIA};
    uint64_t source = bh_source_open(&desc, config.bytes, config.length);
    uint64_t port = harness_announced_port(source);
    EXPECT(port != 0u);
    harness_wait_for_picture(source, HARNESS_FRAMES_BEFORE_SOUND);
    dispatch_group_leave(g_samples_held);
    harness_wait_for_picture(source, HARNESS_CLIP_FRAMES + HARNESS_FRAMES_BEFORE_SOUND);
    BhAudioStamp stamp = {0};
    EXPECT(bh_audio_read(port, g_harness_sound, HARNESS_RING_FRAMES * 2u, &stamp) > 0u);
    [NSFileManager.defaultManager removeItemAtPath:path error:nil];
    bh_source_close(source);
    bh_shutdown();
}

#define HARNESS_LOSE_AT_READ 10u
#define HARNESS_QUEUED_PICTURES 2u

#define HARNESS_KEPT_TIMES 64u
#define HARNESS_TIMES_WITH_LOOP 34u
#define HARNESS_ROUNDING_NS 1000u

static IMP g_note_pictures;
static IMP g_publish;
static uint64_t g_published_ns[HARNESS_KEPT_TIMES];
static _Atomic uint32_t g_published;
static IMP g_copy_direct_sample;
static __weak id g_direct_pictures;
static _Atomic uint32_t g_reads;
static _Atomic uint32_t g_lost_reads;
static _Atomic uint32_t g_system_reads;
static CMSampleBufferRef g_queued[HARNESS_QUEUED_PICTURES];
static uint32_t g_queued_count;

static CMSampleBufferRef harness_note_pictures(id pictures, SEL selector) CF_RETURNS_RETAINED {
    g_direct_pictures = pictures;
    return ((CMSampleBufferRef (*)(id, SEL))g_note_pictures)(pictures, selector);
}

static void harness_publish(id source, SEL selector, CVPixelBufferRef picture, uint64_t pts_ns, uint32_t flags) {
    uint32_t index = atomic_load(&g_published);
    if (index < HARNESS_KEPT_TIMES) {
        g_published_ns[index] = pts_ns;
        atomic_store(&g_published, index + 1u);
    }
    ((void (*)(id, SEL, CVPixelBufferRef, uint64_t, uint32_t))g_publish)(source, selector, picture, pts_ns, flags);
}

static void harness_lose_decoder(void) {
    id pictures = g_direct_pictures;
    Ivar session = class_getInstanceVariable(object_getClass(pictures), "session");
    EXPECT(session != NULL);
    VTDecompressionSessionRef lost = *(VTDecompressionSessionRef *)((uint8_t *)(__bridge void *)pictures + ivar_getOffset(session));
    VTDecompressionSessionInvalidate(lost);
}

static CMSampleBufferRef harness_create_with_losses(id generator, SEL selector, id request, NSError **error) CF_RETURNS_RETAINED {
    uint32_t read = atomic_fetch_add(&g_reads, 1u) + 1u;
    if (read >= HARNESS_LOSE_AT_READ && read < HARNESS_LOSE_AT_READ + atomic_load(&g_lost_reads)) {
        harness_lose_decoder();
    }
    return ((CMSampleBufferRef (*)(id, SEL, id, NSError **))g_copy_sample)(generator, selector, request, error);
}

static CMSampleBufferRef harness_count_system_read(id output, SEL selector) CF_RETURNS_RETAINED {
    if ([output isKindOfClass:AVAssetReaderTrackOutput.class]) {
        atomic_fetch_add(&g_system_reads, 1u);
    }
    return ((CMSampleBufferRef (*)(id, SEL))g_copy_direct_sample)(output, selector);
}

static uint64_t harness_open_clip(NSString *path, NSString *extra) {
    NSData *config = [[NSString stringWithFormat:@"path=%@\n%@", path, extra] dataUsingEncoding:NSUTF8StringEncoding];
    BhSourceDesc desc = {.kind = BH_SRC_MEDIA};
    uint64_t source = bh_source_open(&desc, config.bytes, config.length);
    EXPECT(source != 0u);
    return source;
}

static void harness_play_with_losses(NSString *path, uint32_t lost_reads, bool needs_system) {
    atomic_store(&g_lost_reads, lost_reads);
    g_note_pictures = method_setImplementation(class_getInstanceMethod(NSClassFromString(@"BhMacDirectPictures"),
        @selector(copyNextSampleBuffer)), (IMP)harness_note_pictures);
    g_publish = method_setImplementation(class_getInstanceMethod(BhMacSource.class,
        @selector(publishPixelBuffer:ptsNs:flags:)), (IMP)harness_publish);
    g_copy_sample = method_setImplementation(class_getInstanceMethod(AVSampleBufferGenerator.class,
        @selector(createSampleBufferForRequest:error:)), (IMP)harness_create_with_losses);
    g_copy_direct_sample = method_setImplementation(class_getInstanceMethod(AVAssetReaderTrackOutput.class,
        @selector(copyNextSampleBuffer)), (IMP)harness_count_system_read);
    uint64_t source = harness_open_clip(path, @"loop=1");
    uint64_t deadline = bh_now_ns() + HARNESS_EVENT_TIMEOUT_NS;
    while (atomic_load(&g_published) < HARNESS_TIMES_WITH_LOOP) {
        EXPECT(bh_now_ns() < deadline);
        usleep(500);
    }
    for (uint32_t picture = 0u; picture < HARNESS_TIMES_WITH_LOOP; ++picture) {
        uint64_t wanted = g_published_ns[0] + picture * BH_MAC_NS_PER_SECOND / HARNESS_CLIP_FPS;
        uint64_t shown = g_published_ns[picture];
        EXPECT((shown > wanted ? shown - wanted : wanted - shown) < HARNESS_ROUNDING_NS);
    }
    EXPECT(atomic_load(&g_reads) >= HARNESS_LOSE_AT_READ);
    EXPECT((atomic_load(&g_system_reads) > 0u) == needs_system);
    [NSFileManager.defaultManager removeItemAtPath:path error:nil];
    bh_source_close(source);
    bh_shutdown();
}

static void harness_lose_decoder_of(AVVideoCodecType codec, bool reordered) {
    harness_start();
    harness_play_with_losses(harness_encoded_clip(codec, reordered), 1u, false);
}

static void harness_check_lost_decoder(void) {
    harness_lose_decoder_of(AVVideoCodecTypeH264, false);
}

static void harness_check_lost_decoder_reordered(void) {
    harness_lose_decoder_of(AVVideoCodecTypeH264, true);
}

static void harness_check_lost_hevc_decoder(void) {
    harness_lose_decoder_of(AVVideoCodecTypeHEVC, false);
}

static void harness_check_lost_hevc_decoder_reordered(void) {
    harness_lose_decoder_of(AVVideoCodecTypeHEVC, true);
}

static void harness_check_refused_decoder(void) {
    harness_start();
    harness_play_with_losses(harness_compressed_clip(), HARNESS_CLIP_FRAMES * 4u, true);
}

static void harness_check_broken_clip(void) {
    harness_start();
    NSString *path = harness_compressed_clip();
    NSMutableData *bytes = [NSMutableData dataWithContentsOfFile:path];
    AVSampleCursor *cursor = harness_first_sample(path);
    EXPECT([cursor stepInDecodeOrderByCount:HARNESS_LOSE_AT_READ] == HARNESS_LOSE_AT_READ);
    AVSampleCursorStorageRange broken = cursor.currentSampleStorageRange;
    EXPECT(broken.offset > 0 && broken.length > 0);
    memset((uint8_t *)bytes.mutableBytes + broken.offset, 0xff, (size_t)broken.length);
    EXPECT([bytes writeToFile:path atomically:YES]);
    uint64_t source = harness_open_clip(path, @"loop=1");
    BhEvent event = {0};
    uint64_t deadline = bh_now_ns() + HARNESS_EVENT_TIMEOUT_NS;
    while (event.kind != BH_EV_SOURCE_STATE || event.subject != source) {
        EXPECT(bh_now_ns() < deadline);
        if (bh_events_poll(&event, 1u) == 0u) {
            usleep(500);
        }
    }
    EXPECT(event.code != 0u);
    EXPECT(harness_latched(source).seq == HARNESS_LOSE_AT_READ);
    [NSFileManager.defaultManager removeItemAtPath:path error:nil];
    bh_source_close(source);
    bh_shutdown();
}

static CMSampleBufferRef harness_keep_direct_sample(id pictures, SEL selector) CF_RETURNS_RETAINED {
    g_direct_pictures = pictures;
    CMSampleBufferRef sample = ((CMSampleBufferRef (*)(id, SEL))g_copy_direct_sample)(pictures, selector);
    if (sample != NULL && g_queued_count < HARNESS_QUEUED_PICTURES) {
        g_queued[g_queued_count++] = (CMSampleBufferRef)CFRetain(sample);
    }
    return sample;
}

static CVPixelBufferRef harness_waiting_picture(void) CF_RETURNS_RETAINED {
    id pictures = g_direct_pictures;
    Ivar decoded = class_getInstanceVariable(object_getClass(pictures), "decoded");
    Ivar lock = class_getInstanceVariable(object_getClass(pictures), "lock");
    EXPECT(decoded != NULL && lock != NULL);
    os_unfair_lock_t held = (os_unfair_lock_t)((uint8_t *)(__bridge void *)pictures + ivar_getOffset(lock));
    os_unfair_lock_lock(held);
    CVPixelBufferRef waiting = (CVPixelBufferRef)CFBridgingRetain([object_getIvar(pictures, decoded) allValues].firstObject);
    os_unfair_lock_unlock(held);
    return waiting;
}

static void harness_expect_release_at_stop(NSString *path, uint32_t free_reads, bool reordered) {
    atomic_store(&g_free_reads, free_reads);
    g_copy_direct_sample = method_setImplementation(class_getInstanceMethod(NSClassFromString(@"BhMacDirectPictures"),
        @selector(copyNextSampleBuffer)), (IMP)harness_keep_direct_sample);
    harness_hold_samples_of(AVSampleBufferGenerator.class, @selector(createSampleBufferForRequest:error:), (IMP)harness_create_sample);
    uint64_t source = harness_open_clip(path, @"loop=1");
    uint64_t deadline = bh_now_ns() + HARNESS_EVENT_TIMEOUT_NS;
    while (atomic_load(&g_held_reads) == 0u) {
        EXPECT(bh_now_ns() < deadline);
        usleep(500);
    }
    EXPECT(g_queued_count > 0u);
    CVPixelBufferRef waiting = NULL;
    while (reordered && waiting == NULL) {
        EXPECT(bh_now_ns() < deadline);
        usleep(500);
        @autoreleasepool {
            waiting = harness_waiting_picture();
        }
    }
    bh_source_close(source);
    for (uint32_t picture = 0u; picture < g_queued_count; ++picture) {
        EXPECT(CFGetRetainCount(g_queued[picture]) == 1);
        CFRelease(g_queued[picture]);
    }
    if (waiting != NULL) {
        while (CFGetRetainCount(waiting) > 1) {
            EXPECT(bh_now_ns() < deadline);
            usleep(500);
        }
        CFRelease(waiting);
    }
    dispatch_group_leave(g_samples_held);
    while (g_direct_pictures != nil) {
        EXPECT(bh_now_ns() < deadline);
        usleep(500);
    }
    EXPECT(atomic_load(&g_held_reads) == 1u);
    [NSFileManager.defaultManager removeItemAtPath:path error:nil];
    bh_shutdown();
}

static void harness_check_stopped_read(void) {
    harness_start();
    harness_expect_release_at_stop(harness_compressed_clip(), HARNESS_QUEUED_PICTURES, false);
}

static void harness_check_stopped_read_reordered(void) {
    harness_start();
    harness_expect_release_at_stop(harness_encoded_clip(AVVideoCodecTypeH264, true), HARNESS_QUEUED_PICTURES, true);
}

static uint64_t harness_published(uint64_t source, uint64_t *pts_ns) {
    BhSourceFrame frame = harness_latched(source);
    *pts_ns = frame.pts_ns;
    return frame.seq;
}

static void harness_deliver(BhMacScreenStream *stream, CVPixelBufferRef picture, uint64_t pts_ns) {
    CMVideoFormatDescriptionRef format = NULL;
    EXPECT(CMVideoFormatDescriptionCreateForImageBuffer(NULL, picture, &format) == noErr);
    CMSampleTimingInfo timing = {.duration = kCMTimeInvalid, .decodeTimeStamp = kCMTimeInvalid,
                                 .presentationTimeStamp = CMTimeMake((int64_t)pts_ns, (int32_t)BH_MAC_NS_PER_SECOND)};
    CMSampleBufferRef sample = NULL;
    EXPECT(CMSampleBufferCreateReadyWithImageBuffer(NULL, picture, format, &timing, &sample) == noErr);
    NSArray *attachments = (__bridge NSArray *)CMSampleBufferGetSampleAttachmentsArray(sample, true);
    ((NSMutableDictionary *)attachments.firstObject)[SCStreamFrameInfoStatus] = @(SCFrameStatusComplete);
    SCStream *capture = stream->stream;
    [stream stream:capture didOutputSampleBuffer:sample ofType:SCStreamOutputTypeScreen];
    CFRelease(sample);
    CFRelease(format);
}

static bool harness_is_held(CVPixelBufferRef picture) {
    CVPixelBufferRef unheld = harness_screen_picture();
    int32_t resting = IOSurfaceGetUseCount(CVPixelBufferGetIOSurface(unheld));
    CVPixelBufferRelease(unheld);
    return IOSurfaceGetUseCount(CVPixelBufferGetIOSurface(picture)) != resting;
}

static void harness_wait_until_released(CVPixelBufferRef picture) {
    uint64_t deadline = bh_now_ns() + HARNESS_EVENT_TIMEOUT_NS;
    while (harness_is_held(picture)) {
        EXPECT(bh_now_ns() < deadline);
        usleep(500);
    }
}

static bool harness_feed_screen(HarnessScreen *screen, CVPixelBufferRef picture) {
    uint64_t before_pts = 0u;
    uint64_t before = harness_published(screen->source, &before_pts);
    uint64_t pts_ns = ++screen->fed * 1000000u;
    @autoreleasepool {
        harness_deliver(screen->stream, picture, pts_ns);
    }
    uint64_t after_pts = 0u;
    uint64_t after = harness_published(screen->source, &after_pts);
    EXPECT(after == before || (after == before + 1u && after_pts == pts_ns));
    EXPECT(after != before || after_pts == before_pts);
    return after != before;
}

static bool harness_feed_picture(HarnessScreen *screen, CVPixelBufferRef CF_CONSUMED picture) {
    bool published = harness_feed_screen(screen, picture);
    CVPixelBufferRelease(picture);
    return published;
}

static void harness_close_screen(HarnessScreen *screen) {
    screen->stream = nil;
    bh_source_close(screen->source);
    bh_shutdown();
}

static void harness_check_repeated_captures(void) {
    enum { REPEATS = 60 };
    HarnessScreen screen = harness_open_screen();
    CVPixelBufferRef pictures[3] = {harness_screen_picture(), harness_screen_picture(), harness_screen_picture()};
    uint32_t published = 0u;
    for (uint32_t frame = 0; frame < REPEATS; ++frame) {
        published += harness_feed_screen(&screen, pictures[frame % 3u]) ? 1u : 0u;
    }
    EXPECT(published == 1u);
    BhGfxStats stats;
    EXPECT(bh_gfx_stats(&stats) == 1u && stats.readback_bytes == 0u);
    harness_close_screen(&screen);
    for (uint32_t index = 0; index < 3u; ++index) {
        harness_wait_until_released(pictures[index]);
        CVPixelBufferRelease(pictures[index]);
    }
}

static void harness_check_captured_changes(void) {
    enum { LAST_COLUMN = HARNESS_SCREEN_WIDTH - 1, LAST_ROW = HARNESS_SCREEN_HEIGHT - 1 };
    static const struct { size_t column, row, channel; uint8_t bits; } changes[] = {
        {0u, 0u, 0u, 0xffu}, {LAST_COLUMN, 0u, 1u, 0xffu}, {0u, LAST_ROW, 2u, 0xffu}, {LAST_COLUMN, LAST_ROW, 0u, 0xffu},
        {LAST_COLUMN / 2, 0u, 0u, 1u}, {LAST_COLUMN / 2, LAST_ROW, 1u, 1u}, {0u, LAST_ROW / 2, 2u, 1u},
        {LAST_COLUMN, LAST_ROW / 2, 0u, 1u}, {LAST_COLUMN / 2, LAST_ROW / 2, 3u, 0xffu}, {LAST_COLUMN, LAST_ROW, 3u, 1u}
    };
    HarnessScreen screen = harness_open_screen();
    EXPECT(harness_feed_picture(&screen, harness_screen_picture()));
    for (size_t index = 0; index < sizeof(changes) / sizeof(changes[0]); ++index) {
        EXPECT(!harness_feed_picture(&screen, harness_screen_picture()));
        for (uint32_t direction = 0; direction < 2u; ++direction) {
            uint8_t bits = direction == 0u ? changes[index].bits : 0u;
            CVPixelBufferRef picture = harness_changed_picture(changes[index].column, changes[index].row, changes[index].channel, bits);
            EXPECT(harness_feed_screen(&screen, picture));
            harness_feed_screen(&screen, picture);
            EXPECT(!harness_feed_screen(&screen, picture));
            CVPixelBufferRelease(picture);
        }
    }
    harness_close_screen(&screen);
}

static _Atomic uint32_t g_render_passes;
static IMP g_render_encoder;

static id harness_render_encoder(id commands, SEL selector, MTLRenderPassDescriptor *descriptor) {
    atomic_fetch_add(&g_render_passes, 1u);
    return ((id (*)(id, SEL, MTLRenderPassDescriptor *))g_render_encoder)(commands, selector, descriptor);
}

static void harness_count_render_passes(void) {
    id<MTLCommandBuffer> sample = [[bh_mac_device() newCommandQueue] commandBuffer];
    Method render = class_getInstanceMethod(object_getClass(sample), @selector(renderCommandEncoderWithDescriptor:));
    EXPECT(render != NULL);
    g_render_encoder = method_setImplementation(render, (IMP)harness_render_encoder);
}

static void harness_check_compare_steps(void) {
    HarnessScreen screen = harness_open_screen();
    harness_count_render_passes();
    CVPixelBufferRef pictures[2] = {harness_screen_picture(), harness_changed_picture(3u, 5u, 0u, 1u)};
    uint32_t fed = 0u;
    EXPECT(harness_feed_screen(&screen, pictures[fed++ % 2u]) && atomic_load(&g_render_passes) == 0u);
    static const uint32_t skipped[] = {1u, 2u, 4u, 8u, 8u, 8u};
    for (uint32_t round = 0; round < 2u; ++round) {
        for (size_t step = 0; step < sizeof(skipped) / sizeof(skipped[0]); ++step) {
            uint32_t before = atomic_load(&g_render_passes);
            for (uint32_t frame = 0; frame <= skipped[step]; ++frame) {
                EXPECT(harness_feed_screen(&screen, pictures[fed++ % 2u]));
                EXPECT(atomic_load(&g_render_passes) == before + 1u);
            }
        }
        EXPECT(!harness_feed_screen(&screen, pictures[(fed - 1u) % 2u]));
    }
    CVPixelBufferRelease(pictures[0]);
    CVPixelBufferRelease(pictures[1]);
    harness_close_screen(&screen);
}

static void harness_check_captured_padding(void) {
    HarnessScreen screen = harness_open_screen();
    CVPixelBufferRef shown = harness_screen_picture();
    CVPixelBufferRef padded = harness_screen_picture();
    size_t stride = CVPixelBufferGetBytesPerRow(padded);
    EXPECT(stride > HARNESS_SCREEN_WIDTH * 4u);
    CVPixelBufferLockBaseAddress(padded, 0);
    uint8_t *bytes = CVPixelBufferGetBaseAddress(padded);
    for (size_t row = 0; row < HARNESS_SCREEN_HEIGHT; ++row) {
        for (size_t offset = HARNESS_SCREEN_WIDTH * 4u; offset < stride; ++offset) {
            bytes[row * stride + offset] ^= 0xffu;
        }
    }
    CVPixelBufferUnlockBaseAddress(padded, 0);
    EXPECT(harness_feed_screen(&screen, shown));
    EXPECT(!harness_feed_screen(&screen, padded));
    CVPixelBufferRelease(shown);
    CVPixelBufferRelease(padded);
    harness_close_screen(&screen);
}

static void harness_check_captured_sizes(void) {
    static const size_t sizes[][2] = {{200u, 100u}, {200u, 101u}, {200u, 100u}, {201u, 100u}, {200u, 100u}, {120u, 60u}};
    HarnessScreen screen = harness_open_screen();
    for (size_t index = 0; index < sizeof(sizes) / sizeof(sizes[0]); ++index) {
        CVPixelBufferRef picture = harness_picture(sizes[index][0], sizes[index][1], kCVPixelFormatType_32BGRA);
        harness_feed_screen(&screen, picture);
        BhSourceFrame frame = harness_latched(screen.source);
        EXPECT(frame.width == sizes[index][0] && frame.height == sizes[index][1]);
        BhMacTexture *texture = bh_mac_lookup(frame.texture, BhMacTexture.class);
        EXPECT(texture->width == sizes[index][0] && texture->height == sizes[index][1]);
        EXPECT(!harness_feed_screen(&screen, picture));
        CVPixelBufferRelease(picture);
    }
    harness_close_screen(&screen);
}

static void harness_check_missing_pipeline(void) {
    HarnessScreen screen = harness_open_screen();
    CVPixelBufferRef picture = harness_screen_picture();
    EXPECT(harness_feed_screen(&screen, picture));
    EXPECT(!harness_feed_screen(&screen, picture));
    id<MTLRenderPipelineState> pipeline = g_compare_pipeline;
    g_compare_pipeline = nil;
    for (uint32_t frame = 0; frame < 20u; ++frame) {
        EXPECT(harness_feed_screen(&screen, picture));
    }
    g_compare_pipeline = pipeline;
    CVPixelBufferRelease(picture);
    harness_close_screen(&screen);
}

static void harness_check_captured_motion(void) {
    enum { FRAMES = 400 };
    HarnessScreen screen = harness_open_screen();
    harness_count_render_passes();
    CVPixelBufferRef first = harness_screen_picture();
    CVPixelBufferRef second = harness_changed_picture(3u, 5u, 0u, 1u);
    for (uint32_t frame = 0; frame < FRAMES; ++frame) {
        EXPECT(harness_feed_screen(&screen, frame % 2u == 0u ? first : second));
    }
    uint32_t compares = atomic_load(&g_render_passes);
    EXPECT(compares >= FRAMES / (BH_MAC_UNCOMPARED_FRAMES_MAX + 1u) && compares <= FRAMES / BH_MAC_UNCOMPARED_FRAMES_MAX);
    uint32_t extra = 0u;
    while (harness_feed_screen(&screen, second)) {
        extra += 1u;
    }
    EXPECT(extra <= BH_MAC_UNCOMPARED_FRAMES_MAX);
    EXPECT(harness_feed_screen(&screen, first));
    CVPixelBufferRelease(first);
    CVPixelBufferRelease(second);
    harness_close_screen(&screen);
}

static void harness_check_captured_layouts(void) {
    static const struct { size_t width, height; } layouts[] = {
        {HARNESS_SCREEN_WIDTH + 1u, HARNESS_SCREEN_HEIGHT},
        {HARNESS_SCREEN_WIDTH, HARNESS_SCREEN_HEIGHT},
        {HARNESS_SCREEN_WIDTH, HARNESS_SCREEN_HEIGHT + 1u},
        {HARNESS_SCREEN_WIDTH, HARNESS_SCREEN_HEIGHT}
    };
    HarnessScreen screen = harness_open_screen();
    for (size_t index = 0; index < 2u * sizeof(layouts) / sizeof(layouts[0]); ++index) {
        size_t layout = index % (sizeof(layouts) / sizeof(layouts[0]));
        CVPixelBufferRef picture = harness_picture(layouts[layout].width, layouts[layout].height, kCVPixelFormatType_32BGRA);
        EXPECT(harness_feed_screen(&screen, picture));
        EXPECT(!harness_feed_screen(&screen, picture));
        CVPixelBufferRelease(picture);
    }
    CVPixelBufferRef planar = harness_picture(HARNESS_SCREEN_WIDTH + 1u, HARNESS_SCREEN_HEIGHT + 1u,
                                              kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
    EXPECT(harness_feed_screen(&screen, planar));
    EXPECT(harness_feed_screen(&screen, planar));
    CVPixelBufferRelease(planar);
    EXPECT(harness_feed_picture(&screen, harness_screen_picture()));
    harness_close_screen(&screen);
}

static void harness_wait_until_running(HarnessScreen *screen, uint64_t runs) {
    uint64_t deadline = bh_now_ns() + HARNESS_EVENT_TIMEOUT_NS;
    while (atomic_load(&screen->stream->captureRun) != runs) {
        EXPECT(bh_now_ns() < deadline);
        usleep(200);
    }
}

static void (^g_before_commit)(void);
static IMP g_commit;
static IMP g_status;
static bool g_withholds_commits;
static id<MTLCommandBuffer> g_withheld_commands;
static _Atomic uint32_t g_fail_commands;

static void harness_commit(id commands, SEL selector) {
    void (^before_commit)(void) = g_before_commit;
    g_before_commit = nil;
    if (before_commit != nil) {
        before_commit();
    }
    if (g_withholds_commits) {
        g_withheld_commands = commands;
        return;
    }
    ((void (*)(id, SEL))g_commit)(commands, selector);
}

static MTLCommandBufferStatus harness_status(id commands, SEL selector) {
    return atomic_load(&g_fail_commands) != 0u ? MTLCommandBufferStatusError
                                              : ((MTLCommandBufferStatus (*)(id, SEL))g_status)(commands, selector);
}

static void harness_intercept_commands(void) {
    id<MTLCommandBuffer> sample = [[bh_mac_device() newCommandQueue] commandBuffer];
    Method commit = class_getInstanceMethod(object_getClass(sample), @selector(commit));
    Method status = class_getInstanceMethod(object_getClass(sample), @selector(status));
    EXPECT(commit != NULL && status != NULL);
    g_commit = method_setImplementation(commit, (IMP)harness_commit);
    g_status = method_setImplementation(status, (IMP)harness_status);
}

static void harness_check_capture_restart(void) {
    HarnessScreen screen = harness_open_screen();
    harness_intercept_commands();
    EXPECT(harness_feed_picture(&screen, harness_screen_picture()));
    EXPECT(!harness_feed_picture(&screen, harness_screen_picture()));
    bh_source_active(screen.source, 0u);
    harness_wait_until_running(&screen, 1u);
    bh_source_active(screen.source, 1u);
    harness_wait_until_running(&screen, 2u);
    EXPECT(harness_feed_picture(&screen, harness_screen_picture()));
    EXPECT(!harness_feed_picture(&screen, harness_screen_picture()));
    uint64_t source = screen.source;
    HarnessScreen *running = &screen;
    __block bool stopped = false;
    g_before_commit = ^{
        bh_source_active(source, 0u);
        harness_wait_until_running(running, 3u);
        stopped = true;
    };
    EXPECT(!harness_feed_picture(&screen, harness_changed_picture(9u, 9u, 0u, 1u)));
    EXPECT(stopped);
    bh_source_active(source, 1u);
    harness_wait_until_running(&screen, 4u);
    EXPECT(harness_feed_picture(&screen, harness_changed_picture(9u, 9u, 0u, 1u)));
    harness_close_screen(&screen);
}

static void harness_check_captured_close(void) {
    __block HarnessScreen screen = harness_open_screen();
    harness_intercept_commands();
    CVPixelBufferRef shown = harness_screen_picture();
    CVPixelBufferRef next = harness_changed_picture(9u, 9u, 0u, 1u);
    EXPECT(harness_feed_screen(&screen, shown));
    uint64_t source = screen.source;
    BhMacSource *closing = nil;
    @autoreleasepool {
        closing = bh_mac_source_find(source);
    }
    __block bool closed = false;
    g_before_commit = ^{
        bh_source_close(source);
        harness_wait_until_running(&screen, 1u);
        closed = true;
    };
    @autoreleasepool {
        harness_deliver(screen.stream, next, 2000000u);
    }
    uint64_t pts_ns = 0u;
    EXPECT(closed && closing->closed && harness_published(source, &pts_ns) == 0u);
    harness_wait_until_released(next);
    screen.stream = nil;
    closing = nil;
    harness_wait_until_released(shown);
    CVPixelBufferRelease(shown);
    CVPixelBufferRelease(next);
    bh_shutdown();
}

static void harness_check_captured_reopen(void) {
    HarnessScreen old = harness_open_screen();
    HarnessScreen reopened = {0};
    HarnessScreen *closed = &old;
    HarnessScreen *opened = &reopened;
    harness_intercept_commands();
    g_stops_allowed = dispatch_group_create();
    dispatch_group_enter(g_stops_allowed);
    CVPixelBufferRef shown = harness_screen_picture();
    CVPixelBufferRef compared = harness_changed_picture(9u, 9u, 0u, 1u);
    CVPixelBufferRef late = harness_changed_picture(10u, 9u, 0u, 1u);
    CVPixelBufferRef fresh = harness_screen_picture();
    EXPECT(harness_feed_screen(&old, shown));
    BhMacSource *closing = nil;
    @autoreleasepool {
        closing = bh_mac_source_find(old.source);
    }
    g_before_commit = ^{
        harness_close_promptly(closed->source);
        *opened = harness_add_screen();
        harness_wait_until_running(closed, 1u);
    };
    @autoreleasepool {
        harness_deliver(old.stream, compared, 2000000u);
        EXPECT(reopened.source != 0u && closing->slot == bh_mac_source_find(reopened.source)->slot);
    }
    uint64_t pts_ns = 0u;
    EXPECT(harness_published(reopened.source, &pts_ns) == 0u);
    harness_wait_until_released(compared);
    @autoreleasepool {
        harness_deliver(old.stream, late, 3000000u);
    }
    EXPECT(harness_published(reopened.source, &pts_ns) == 0u);
    EXPECT(harness_feed_screen(&reopened, fresh));
    EXPECT(!harness_feed_screen(&reopened, fresh));
    @autoreleasepool {
        harness_deliver(old.stream, late, 4000000u);
    }
    EXPECT(harness_published(reopened.source, &pts_ns) == 1u && pts_ns == 1000000u);
    EXPECT(atomic_load(&reopened.stream->captureRun) == 0u);
    __weak BhMacScreenStream *stopping = old.stream;
    old.stream = nil;
    closing = nil;
    harness_wait_until_released(shown);
    EXPECT(stopping != nil);
    dispatch_group_leave(g_stops_allowed);
    harness_wait_until_released(late);
    EXPECT(stopping == nil);
    harness_close_screen(&reopened);
    harness_wait_until_released(fresh);
    CVPixelBufferRelease(shown);
    CVPixelBufferRelease(compared);
    CVPixelBufferRelease(late);
    CVPixelBufferRelease(fresh);
}

static void harness_check_unproven_compares(void) {
    HarnessScreen screen = harness_open_screen();
    harness_intercept_commands();
    CVPixelBufferRef picture = harness_screen_picture();
    EXPECT(harness_feed_screen(&screen, picture));
    EXPECT(!harness_feed_screen(&screen, picture));
    atomic_store(&g_fail_commands, 1u);
    EXPECT(harness_feed_screen(&screen, picture));
    atomic_store(&g_fail_commands, 0u);
    EXPECT(harness_feed_screen(&screen, picture));
    EXPECT(!harness_feed_screen(&screen, picture));
    CVPixelBufferRelease(picture);
    harness_close_screen(&screen);
}

static _Atomic uint32_t g_command_buffers;
static IMP g_command_buffer;

static id harness_command_buffer(id queue, SEL selector) {
    atomic_fetch_add(&g_command_buffers, 1u);
    return ((id (*)(id, SEL))g_command_buffer)(queue, selector);
}

static void harness_check_late_compare(void) {
    enum { LATE_FRAMES = 200 };
    HarnessScreen screen = harness_open_screen();
    harness_intercept_commands();
    Method create = class_getInstanceMethod(object_getClass([bh_mac_device() newCommandQueue]), @selector(commandBuffer));
    EXPECT(create != NULL);
    g_command_buffer = method_setImplementation(create, (IMP)harness_command_buffer);
    CVPixelBufferRef pictures[4] = {harness_screen_picture(), harness_screen_picture(), harness_screen_picture(), harness_screen_picture()};
    EXPECT(harness_feed_screen(&screen, pictures[0]));
    double patience = g_compare_timeout_seconds;
    EXPECT(g_shipped_compare_seconds == 0.016);
    g_compare_timeout_seconds = g_shipped_compare_seconds;
    g_withholds_commits = true;
    uint64_t began = bh_now_ns();
    EXPECT(harness_feed_screen(&screen, pictures[1]));
    EXPECT(bh_now_ns() - began >= 16000000u);
    EXPECT(atomic_load(&g_command_buffers) == 1u);
    for (uint32_t frame = 0; frame < LATE_FRAMES; ++frame) {
        EXPECT(harness_feed_screen(&screen, pictures[2u + frame % 2u]));
    }
    EXPECT(atomic_load(&g_command_buffers) == 1u);
    EXPECT(!harness_is_held(pictures[0]) && !harness_is_held(pictures[1]));
    g_withholds_commits = false;
    g_compare_timeout_seconds = patience;
    id<MTLCommandBuffer> withheld = g_withheld_commands;
    g_withheld_commands = nil;
    [withheld commit];
    [withheld waitUntilCompleted];
    uint32_t published = 0u;
    while (harness_feed_screen(&screen, pictures[0])) {
        published += 1u;
        EXPECT(published <= BH_MAC_UNCOMPARED_FRAMES_MAX);
    }
    EXPECT(atomic_load(&g_command_buffers) == 2u);
    harness_close_screen(&screen);
    for (uint32_t index = 0; index < 4u; ++index) {
        CVPixelBufferRelease(pictures[index]);
    }
}

int main(int argc, char **argv) {
    static const struct {
        const char *name;
        void (*run)(void);
    } checks[] = {
        {"hotkey-events", harness_check_hotkey_events},
        {"hotkey-handler", harness_check_hotkey_handler},
        {"render-callback", harness_check_render_callback},
        {"preview-drawables", harness_check_preview_drawables},
        {"stats-sorts", harness_check_stats_sorts},
        {"shared-conversion", harness_check_shared_conversion},
        {"reuse-converted-frame", harness_check_reuse_converted_frame},
        {"stalled-drawable", harness_check_stalled_drawable},
        {"preview-order", harness_check_preview_order},
        {"unseen-preview", harness_check_unseen_preview},
        {"missed-drawable", harness_check_missed_drawable},
        {"preview-return-shutdown", harness_check_preview_return_shutdown},
        {"lost-frames", harness_check_lost_frames},
        {"text-timer", harness_check_text_timer},
        {"png-alpha", harness_check_png_alpha},
        {"paced-speed", harness_check_paced_speed},
        {"paced-hold", harness_check_paced_hold},
        {"paced-overflow", harness_check_paced_overflow},
        {"unpaced-overflow", harness_check_unpaced_overflow},
        {"paced-seek", harness_check_paced_seek},
        {"loop-tail", harness_check_loop_tail},
        {"held-picture", harness_check_held_picture},
        {"held-second-picture", harness_check_held_second_picture},
        {"held-direct-picture", harness_check_held_direct_picture},
        {"lost-decoder", harness_check_lost_decoder},
        {"lost-decoder-reordered", harness_check_lost_decoder_reordered},
        {"lost-hevc-decoder", harness_check_lost_hevc_decoder},
        {"lost-hevc-decoder-reordered", harness_check_lost_hevc_decoder_reordered},
        {"refused-decoder", harness_check_refused_decoder},
        {"broken-clip", harness_check_broken_clip},
        {"stopped-read", harness_check_stopped_read},
        {"stopped-read-reordered", harness_check_stopped_read_reordered},
        {"held-sound", harness_check_held_sound},
        {"capture-switch", harness_check_capture_switch},
        {"capture-switch-failure", harness_check_capture_switch_failure},
        {"capture-switch-stuck", harness_check_capture_switch_stuck},
        {"capture-close", harness_check_capture_close},
        {"capture-reopen", harness_check_capture_reopen},
        {"camera-reopen", harness_check_camera_reopen},
        {"camera-stuck", harness_check_camera_stuck},
        {"encoder-low-latency", harness_check_encoder_low_latency},
        {"held-encoder", harness_check_held_encoder},
        {"reuse-bound", harness_check_reuse_bound},
        {"encoder-isolation", harness_check_encoder_isolation},
        {"shared-pool-release", harness_check_shared_pool_release},
        {"encoder-target-release", harness_check_encoder_target_release},
        {"preview-place-release", harness_check_preview_place_release},
        {"repeated-captures", harness_check_repeated_captures},
        {"captured-changes", harness_check_captured_changes},
        {"captured-motion", harness_check_captured_motion},
        {"captured-layouts", harness_check_captured_layouts},
        {"capture-restart", harness_check_capture_restart},
        {"captured-close", harness_check_captured_close},
        {"captured-reopen", harness_check_captured_reopen},
        {"unproven-compares", harness_check_unproven_compares},
        {"late-compare", harness_check_late_compare},
        {"compare-steps", harness_check_compare_steps},
        {"captured-padding", harness_check_captured_padding},
        {"captured-sizes", harness_check_captured_sizes},
        {"missing-pipeline", harness_check_missing_pipeline}
    };
    @autoreleasepool {
        for (size_t index = 0; index < sizeof(checks) / sizeof(checks[0]); ++index) {
            if (argc == 2 && strcmp(argv[1], checks[index].name) == 0) {
                checks[index].run();
                return 0;
            }
        }
    }
    return 2;
}
