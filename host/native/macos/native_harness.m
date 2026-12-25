#include "fxplug_mac.m"
#include "hotkey_mac.m"
#import <objc/runtime.h>

#define HARNESS_KEY_F18 79u
#define HARNESS_MODIFIERS 6400u
#define HARNESS_LOW_PASS_SUBTYPE 0x6c706173u
#define HARNESS_APPLE_MANUFACTURER 0x6170706cu
#define HARNESS_EVENT_TIMEOUT_NS 5000000000ull
#define HARNESS_PREVIEW_SUBMITS 11u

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

int main(int argc, char **argv) {
    static const struct {
        const char *name;
        void (*run)(void);
    } checks[] = {
        {"hotkey-events", harness_check_hotkey_events},
        {"hotkey-handler", harness_check_hotkey_handler},
        {"render-callback", harness_check_render_callback},
        {"preview-drawables", harness_check_preview_drawables}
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
