#include "capture_sck.m"
#include "fxplug_mac.m"
#include "hotkey_mac.m"
#import <ImageIO/ImageIO.h>
#import <objc/runtime.h>
#include <dlfcn.h>

#define HARNESS_KEY_F18 79u
#define HARNESS_MODIFIERS 6400u
#define HARNESS_LOW_PASS_SUBTYPE 0x6c706173u
#define HARNESS_APPLE_MANUFACTURER 0x6170706cu
#define HARNESS_EVENT_TIMEOUT_NS 5000000000ull
#define HARNESS_PREVIEW_SUBMITS 11u
#define HARNESS_STATS_CALLS 1000u
#define HARNESS_STATS_REFRESH_NS 250000000ull
#define HARNESS_EDGE 64u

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
    EXPECT(harness_conversions(encodes + 1, 1u, items, 2u) == 1u);
    bh_enc_close(twin);
    bh_enc_close(full_range);
    BhPacket heads[8];
    static uint8_t bytes[4000000];
    EXPECT(bh_packets_read(0u, heads, 8u, bytes, sizeof(bytes)) == 3u);
    EXPECT(bh_packets_read(1u, heads, 8u, bytes, sizeof(bytes)) == 4u);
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

static void harness_check_unseen_preview(void) {
    harness_start();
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

    bh_preview_close(preview);
    harness_show(main_window, false);
    harness_show(main_window, true);
    EXPECT(bh_gfx_take_preview_return() == 0u);
    main_window->shown = 0;
    preview = bh_preview_open(1u, &rect);
    EXPECT(bh_preview_seen(preview) == 1u);

    bh_preview_close(preview);
    bh_preview_close(projector);
    bh_preview_close(standalone);
    bh_clock_close(clock);
    bh_enc_close(encoder);
    BhPacket heads[8];
    static uint8_t bytes[4000000];
    EXPECT(bh_packets_read(0u, heads, 8u, bytes, sizeof(bytes)) == 1u);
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

static uint64_t harness_open_capture(HarnessCapture *capture) {
    BhMacSource *source = bh_mac_source_create(BH_SRC_DISPLAY);
    EXPECT(source != nil);
    atomic_store(&capture->running, 1u);
    EXPECT(bh_mac_install_switch(source, ^(BOOL active, void (^finished)(NSError *)) {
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
    }));
    return source->handle;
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
        EXPECT(atomic_load(&captures[index].running) == 0u && atomic_load(&captures[index].changing) == 0u);
        EXPECT(atomic_load(&captures[index].overlaps) == 0u);
        EXPECT(atomic_load(&captures[index].starts) + 1u == atomic_load(&captures[index].stops));
        EXPECT(bh_source_active(sources[index], 1u) == 0u && bh_source_starting(sources[index]) == 0u);
    }
    bh_shutdown();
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
    EXPECT(atomic_load(&capture.running) == 0u);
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
        {"stalled-drawable", harness_check_stalled_drawable},
        {"preview-order", harness_check_preview_order},
        {"unseen-preview", harness_check_unseen_preview},
        {"text-timer", harness_check_text_timer},
        {"png-alpha", harness_check_png_alpha},
        {"capture-switch", harness_check_capture_switch},
        {"capture-switch-failure", harness_check_capture_switch_failure},
        {"capture-switch-stuck", harness_check_capture_switch_stuck}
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
