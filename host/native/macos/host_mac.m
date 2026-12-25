#import <AVFoundation/AVFoundation.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <mach/thread_policy.h>
#include <os/lock.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#import "mac_internal.h"

#define BH_MAC_FINAL_WAIT_NS 1500000ull
#define BH_MAC_PARKED_WAIT_SECONDS 0.2

static _Thread_local bool g_rt_promoted = false;

typedef struct BhMacClock {
    uint32_t num;
    uint32_t den;
    uint64_t index;
    uint64_t start_ns;
    _Atomic uint32_t demand;
    dispatch_semaphore_t wake;
} BhMacClock;

static _Atomic uint64_t g_next_handle = 100u;
static os_unfair_lock g_registry_lock = OS_UNFAIR_LOCK_INIT;
static os_unfair_lock g_backing_frame_lock = OS_UNFAIR_LOCK_INIT;
static NSMutableDictionary<NSNumber *, id> *g_registry;
static os_unfair_lock g_source_lock = OS_UNFAIR_LOCK_INIT;
static BhMacSource *g_sources[BH_MAX_SOURCES];
static os_unfair_lock g_event_lock = OS_UNFAIR_LOCK_INIT;
static os_unfair_lock g_activity_lock = OS_UNFAIR_LOCK_INIT;
static id g_activity;
static uint32_t g_activity_users;

uint64_t bh_mac_register(id object) {
    uint64_t handle = atomic_fetch_add_explicit(&g_next_handle, 1u, memory_order_relaxed);
    os_unfair_lock_lock(&g_registry_lock);
    if (g_registry == nil) {
        g_registry = [NSMutableDictionary dictionary];
    }
    g_registry[@(handle)] = object;
    os_unfair_lock_unlock(&g_registry_lock);
    return handle;
}

id bh_mac_lookup(uint64_t handle, Class expected) {
    os_unfair_lock_lock(&g_registry_lock);
    id object = g_registry[@(handle)];
    os_unfair_lock_unlock(&g_registry_lock);
    return [object isKindOfClass:expected] ? object : nil;
}

id bh_mac_unregister(uint64_t handle) {
    os_unfair_lock_lock(&g_registry_lock);
    id object = g_registry[@(handle)];
    [g_registry removeObjectForKey:@(handle)];
    os_unfair_lock_unlock(&g_registry_lock);
    return object;
}

NSArray *bh_mac_objects(Class expected) {
    NSMutableArray *matches = [NSMutableArray array];
    os_unfair_lock_lock(&g_registry_lock);
    for (id object in g_registry.allValues) {
        if ([object isKindOfClass:expected]) {
            [matches addObject:object];
        }
    }
    os_unfair_lock_unlock(&g_registry_lock);
    return matches;
}

void bh_mac_push_event(uint32_t kind, uint32_t code, uint64_t subject, uint64_t a, uint64_t b) {
    BhEvent event = {
        .kind = kind,
        .code = code,
        .subject = subject,
        .a = a,
        .b = b,
        .t_ns = bh_now_ns()
    };
    os_unfair_lock_lock(&g_event_lock);
    bh_common_event_push(&event);
    os_unfair_lock_unlock(&g_event_lock);
}

static bool bh_mac_owns_main_run_loop(void) {
    return pthread_main_np() != 0 && !(NSApp != nil && NSApp.isRunning);
}

static void bh_mac_precise_wait(uint64_t deadline_ns) {
    static mach_timebase_info_data_t timebase;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        mach_timebase_info(&timebase);
    });
    for (uint64_t now = bh_now_ns(); now < deadline_ns; now = bh_now_ns()) {
        uint64_t ticks = (uint64_t)((__uint128_t)(deadline_ns - now) * timebase.denom / timebase.numer);
        mach_wait_until(mach_absolute_time() + ticks);
    }
}

static void bh_mac_pump_until(uint64_t deadline_ns) {
    for (uint64_t now = bh_now_ns(); now + BH_MAC_FINAL_WAIT_NS < deadline_ns; now = bh_now_ns()) {
        double seconds = (double)(deadline_ns - now - BH_MAC_FINAL_WAIT_NS) / 1e9;
        @autoreleasepool {
            if (CFRunLoopRunInMode(kCFRunLoopDefaultMode, seconds, false) == kCFRunLoopRunFinished) {
                bh_mac_precise_wait(deadline_ns - BH_MAC_FINAL_WAIT_NS);
            }
        }
    }
    bh_mac_precise_wait(deadline_ns);
}

void bh_mac_sleep_until(uint64_t deadline_ns) {
    if (bh_mac_owns_main_run_loop()) {
        bh_mac_pump_until(deadline_ns);
        return;
    }
    if (g_rt_promoted) {
        bh_mac_precise_wait(deadline_ns);
        return;
    }
    for (uint64_t now = bh_now_ns(); now < deadline_ns; now = bh_now_ns()) {
        uint64_t remaining = deadline_ns - now;
        struct timespec request = {
            .tv_sec = (time_t)(remaining / BH_MAC_NS_PER_SECOND),
            .tv_nsec = (long)(remaining % BH_MAC_NS_PER_SECOND)
        };
        nanosleep(&request, NULL);
    }
}

bool bh_mac_wait_semaphore(dispatch_semaphore_t semaphore, double seconds) {
    if (!bh_mac_owns_main_run_loop()) {
        return dispatch_semaphore_wait(semaphore, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * 1e9))) == 0;
    }
    uint64_t deadline = bh_now_ns() + (uint64_t)(seconds * 1e9);
    while (dispatch_semaphore_wait(semaphore, DISPATCH_TIME_NOW) != 0) {
        if (bh_now_ns() >= deadline) {
            return false;
        }
        @autoreleasepool {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.002, true);
        }
    }
    return true;
}

void bh_mac_on_main(dispatch_block_t block) {
    if (pthread_main_np() != 0) {
        block();
    } else {
        dispatch_sync(dispatch_get_main_queue(), block);
    }
}

void bh_mac_activity_retain(void) {
    os_unfair_lock_lock(&g_activity_lock);
    if (g_activity_users++ == 0u) {
        g_activity = [NSProcessInfo.processInfo
            beginActivityWithOptions:NSActivityUserInitiated | NSActivityLatencyCritical
                              reason:@"Live video capture and encoding"];
    }
    os_unfair_lock_unlock(&g_activity_lock);
}

void bh_mac_activity_release(void) {
    os_unfair_lock_lock(&g_activity_lock);
    if (g_activity_users > 0u && --g_activity_users == 0u) {
        [NSProcessInfo.processInfo endActivity:g_activity];
        g_activity = nil;
    }
    os_unfair_lock_unlock(&g_activity_lock);
}

uint64_t bh_mac_host_time_to_ns(uint64_t host_time) {
    static mach_timebase_info_data_t timebase;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        mach_timebase_info(&timebase);
    });
    return (uint64_t)((__uint128_t)host_time * timebase.numer / timebase.denom);
}

void bh_mac_copy_text(uint8_t *destination, size_t capacity, NSString *text) {
    memset(destination, 0, capacity);
    NSUInteger used = 0;
    [text getBytes:destination
             maxLength:capacity - 1u
            usedLength:&used
              encoding:NSUTF8StringEncoding
               options:0
                 range:NSMakeRange(0, text.length)
        remainingRange:NULL];
}

@implementation BhMacFrame
- (void)dealloc {
    if (pixelBuffer != NULL) {
        IOSurfaceRef surface = CVPixelBufferGetIOSurface(pixelBuffer);
        if (surface != NULL) {
            IOSurfaceDecrementUseCount(surface);
        }
        CVPixelBufferRelease(pixelBuffer);
    }
}
@end

@implementation BhMacSource {
    _Atomic(void *) _pending;
    _Atomic uint64_t _sequence;
}

- (void)publishPixelBuffer:(CVPixelBufferRef)buffer ptsNs:(uint64_t)ptsNs flags:(uint32_t)flags {
    IOSurfaceRef surface = CVPixelBufferGetIOSurface(buffer);
    if (surface == NULL) {
        return;
    }
    BhMacFrame *frame = [[BhMacFrame alloc] init];
    frame->pixelBuffer = CVPixelBufferRetain(buffer);
    IOSurfaceIncrementUseCount(surface);
    frame->ptsNs = ptsNs;
    frame->flags = flags;
    frame->sequence = atomic_fetch_add_explicit(&_sequence, 1u, memory_order_relaxed) + 1u;
    void *replaced = atomic_exchange_explicit(&_pending, (__bridge_retained void *)frame, memory_order_acq_rel);
    if (replaced != NULL) {
        CFRelease(replaced);
    }
}

- (void)takePending {
    void *pending = atomic_exchange_explicit(&_pending, NULL, memory_order_acq_rel);
    if (pending != NULL) {
        latched = (__bridge_transfer BhMacFrame *)pending;
    }
}

- (void)dealloc {
    void *pending = atomic_exchange_explicit(&_pending, NULL, memory_order_acq_rel);
    if (pending != NULL) {
        CFRelease(pending);
    }
}
@end

BhMacSource *bh_mac_source_create(uint32_t kind) {
    BhMacSource *source = [[BhMacSource alloc] init];
    source->kind = kind;
    source->textureHandles = [NSMutableDictionary dictionary];
    source->handle = bh_mac_register(source);
    bool placed = false;
    os_unfair_lock_lock(&g_source_lock);
    for (uint32_t slot = 0; slot < BH_MAX_SOURCES; ++slot) {
        if (g_sources[slot] == nil) {
            source->slot = slot;
            g_sources[slot] = source;
            placed = true;
            break;
        }
    }
    os_unfair_lock_unlock(&g_source_lock);
    if (!placed) {
        bh_mac_unregister(source->handle);
        bh_common_set_error("source table is full");
        return nil;
    }
    return source;
}

BhMacSource *bh_mac_source_find(uint64_t handle) {
    return bh_mac_lookup(handle, BhMacSource.class);
}

void bh_mac_texture_set_frame(BhMacTexture *texture, BhMacFrame *frame) {
    if (texture == nil) {
        return;
    }
    BhMacFrame *previous = nil;
    os_unfair_lock_lock(&g_backing_frame_lock);
    previous = texture->backingFrame;
    texture->backingFrame = frame;
    os_unfair_lock_unlock(&g_backing_frame_lock);
    (void)previous;
}

BhMacFrame *bh_mac_texture_retain_frame(BhMacTexture *texture) {
    if (texture == nil) {
        return nil;
    }
    os_unfair_lock_lock(&g_backing_frame_lock);
    BhMacFrame *frame = texture->backingFrame;
    os_unfair_lock_unlock(&g_backing_frame_lock);
    return frame;
}

static void bh_mac_forget_textures(BhMacSource *source) {
    if (source->currentTexture != nil) {
        bh_mac_texture_set_frame(source->currentTexture, nil);
        source->currentTexture = nil;
    }
    for (NSNumber *handle in source->textureHandles.allValues) {
        bh_mac_unregister(handle.unsignedLongLongValue);
    }
    [source->textureHandles removeAllObjects];
}

static uint64_t bh_mac_source_texture(BhMacSource *source, BhMacFrame *frame) {
    IOSurfaceRef surface = CVPixelBufferGetIOSurface(frame->pixelBuffer);
    NSNumber *key = @(IOSurfaceGetID(surface));
    NSNumber *existing = source->textureHandles[key];
    BhMacTexture *texture = existing == nil ? nil : bh_mac_lookup(existing.unsignedLongLongValue, BhMacTexture.class);
    if (texture == nil || texture->width != IOSurfaceGetWidth(surface) || texture->height != IOSurfaceGetHeight(surface)) {
        if (source->textureHandles.count >= 12u) {
            bh_mac_forget_textures(source);
        }
        texture = bh_mac_texture_from_surface(surface);
        if (texture == nil) {
            return 0u;
        }
        existing = @(bh_mac_register(texture));
        source->textureHandles[key] = existing;
    }
    if (source->currentTexture != texture) {
        if (source->currentTexture != nil) {
            bh_mac_texture_set_frame(source->currentTexture, nil);
        }
        source->currentTexture = texture;
    }
    bh_mac_texture_set_frame(texture, frame);
    texture->premultiplied = (frame->flags & BH_MAC_FRAME_PREMULTIPLIED) != 0u;
    texture->flippedVertically = (frame->flags & BH_MAC_FRAME_FLIP_Y) != 0u;
    return existing.unsignedLongLongValue;
}

uint64_t bh_sources_latch(BhSourceFrame *frames, size_t cap) {
    @autoreleasepool {
        os_unfair_lock_lock(&g_source_lock);
        for (uint32_t slot = 0; slot < BH_MAX_SOURCES; ++slot) {
            BhMacSource *source = g_sources[slot];
            if (source == nil) {
                bh_common_mailbox_clear(slot);
                continue;
            }
            [source takePending];
            BhMacFrame *frame = source->latched;
            if (frame == nil) {
                continue;
            }
            uint64_t texture = bh_mac_source_texture(source, frame);
            if (texture == 0u) {
                continue;
            }
            BhSourceFrame published = {
                .source = source->handle,
                .texture = texture,
                .pts_ns = frame->ptsNs,
                .seq = frame->sequence,
                .width = (uint32_t)CVPixelBufferGetWidth(frame->pixelBuffer),
                .height = (uint32_t)CVPixelBufferGetHeight(frame->pixelBuffer),
                .format = CVPixelBufferGetPixelFormatType(frame->pixelBuffer),
                .color = 0u,
                .flags = frame->flags & BH_MAC_FRAME_PREMULTIPLIED,
                .rotation = 0u
            };
            bh_common_mailbox_publish(slot, &published);
        }
        os_unfair_lock_unlock(&g_source_lock);
        return bh_common_mailbox_latch_all(frames, cap);
    }
}

static void bh_mac_source_destroy(BhMacSource *source) {
    os_unfair_lock_lock(&g_source_lock);
    g_sources[source->slot] = nil;
    bh_mac_forget_textures(source);
    bh_common_mailbox_clear(source->slot);
    os_unfair_lock_unlock(&g_source_lock);
    bh_mac_unregister(source->handle);
    if (source->closeHandler != nil) {
        source->closeHandler();
    }
    source->closeHandler = nil;
    source->activeHandler = nil;
}

void bh_mac_source_close_all(void) {
    for (BhMacSource *source in bh_mac_objects(BhMacSource.class)) {
        bh_mac_source_destroy(source);
    }
}

uint64_t bh_source_open(const BhSourceDesc *desc, const uint8_t *config, size_t config_len) {
    @autoreleasepool {
        if (desc == NULL || desc->kind < BH_SRC_DISPLAY || desc->kind > BH_SRC_CAMERA) {
            bh_common_set_error("macOS host opens display, window, app and camera sources through bh_source_open");
            return 0u;
        }
        BhMacSource *source = bh_mac_source_create(desc->kind);
        if (source == nil) {
            return 0u;
        }
        NSString *identifier = config != NULL && config_len > 0u
            ? [[NSString alloc] initWithBytes:config length:config_len encoding:NSUTF8StringEncoding]
            : nil;
        bool attached = desc->kind == BH_SRC_CAMERA ? bh_mac_camera_attach(source, desc, identifier)
                                                    : bh_mac_capture_attach(source, desc, identifier);
        if (!attached) {
            bh_mac_source_destroy(source);
            return 0u;
        }
        return source->handle;
    }
}

uint32_t bh_source_update(uint64_t source, const uint8_t *config, size_t config_len) {
    (void)config;
    (void)config_len;
    return bh_mac_source_find(source) != nil ? 1u : 0u;
}

uint32_t bh_source_active(uint64_t source, uint32_t active) {
    @autoreleasepool {
        BhMacSource *found = bh_mac_source_find(source);
        if (found == nil) {
            return 0u;
        }
        if (found->activeHandler != nil) {
            found->activeHandler(active != 0u);
        }
        return 1u;
    }
}

void bh_source_close(uint64_t source) {
    @autoreleasepool {
        BhMacSource *found = bh_mac_source_find(source);
        if (found != nil) {
            bh_mac_source_destroy(found);
        }
    }
}

uint32_t bh_abi_version(void) {
    return BH_ABI_VERSION;
}

uint32_t bh_init(const BhInit *init) {
    if (init == NULL || init->abi != BH_ABI_VERSION) {
        bh_common_set_error("invalid BhInit or ABI mismatch");
        return 0u;
    }
    bh_common_reset();
    return bh_mac_gfx_start() ? 1u : 0u;
}

void bh_shutdown(void) {
    @autoreleasepool {
        bh_mac_web_close_all();
        bh_mac_source_close_all();
        bh_mac_audio_close_all();
        bh_mac_encoders_close_all();
        bh_mac_preview_close_all();
        bh_mac_gfx_release_scratch();
        os_unfair_lock_lock(&g_registry_lock);
        [g_registry removeAllObjects];
        os_unfair_lock_unlock(&g_registry_lock);
        bh_common_reset();
    }
}

uint64_t bh_now_ns(void) {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

uint32_t bh_caps(BhCaps *out) {
    if (out == NULL) {
        return 0u;
    }
    memset(out, 0, sizeof(*out));
    out->os = 1u;
    out->gfx_api = 1u;
    out->encoders = (1ull << BH_BACKEND_VIDEOTOOLBOX);
    out->engines = bh_mac_web_engines_mask();
    out->max_texture = 16384u;
    return 1u;
}

uint64_t bh_last_error(uint8_t *msg, size_t cap) {
    return bh_common_get_error(msg, cap);
}

uint32_t bh_thread_promote(uint32_t role) {
    qos_class_t qos = role == BH_ROLE_AUDIO ? QOS_CLASS_USER_INTERACTIVE : QOS_CLASS_USER_INITIATED;
    pthread_set_qos_class_self_np(qos, 0);
    if (role == BH_ROLE_RENDER || role == BH_ROLE_AUDIO) {
        mach_timebase_info_data_t tb;
        mach_timebase_info(&tb);
        uint64_t period_ns = role == BH_ROLE_AUDIO ? 10000000ull : 16666667ull;
        uint64_t comp_ns = role == BH_ROLE_AUDIO ? 1000000ull : 2000000ull;
        uint64_t constraint_ns = role == BH_ROLE_AUDIO ? 3000000ull : 4000000ull;
        thread_time_constraint_policy_data_t policy;
        policy.period = (uint32_t)((period_ns * tb.denom) / tb.numer);
        policy.computation = (uint32_t)((comp_ns * tb.denom) / tb.numer);
        policy.constraint = (uint32_t)((constraint_ns * tb.denom) / tb.numer);
        policy.preemptible = 1;
        kern_return_t kr = thread_policy_set(
            pthread_mach_thread_np(pthread_self()),
            THREAD_TIME_CONSTRAINT_POLICY,
            (thread_policy_t)&policy,
            THREAD_TIME_CONSTRAINT_POLICY_COUNT
        );
        if (kr == KERN_SUCCESS) {
            g_rt_promoted = true;
            return 1u;
        }
    }
    return 0u;
}

uint64_t bh_events_poll(BhEvent *out, size_t cap) {
    return bh_common_event_poll(out, cap);
}

static uint64_t bh_mac_enum_displays(BhDevice *out, size_t cap) {
    CGDirectDisplayID displays[32];
    uint32_t count = 0;
    if (CGGetActiveDisplayList(32u, displays, &count) != kCGErrorSuccess) {
        bh_common_set_error("cannot list displays");
        return 0u;
    }
    for (uint32_t index = 0; index < count && index < cap && out != NULL; ++index) {
        BhDevice *device = &out[index];
        memset(device, 0, sizeof(*device));
        device->id = displays[index];
        device->kind = BH_SRC_DISPLAY;
        device->flags = CGDisplayIsMain(displays[index]) ? 1u : 0u;
        CGDisplayModeRef mode = CGDisplayCopyDisplayMode(displays[index]);
        if (mode != NULL) {
            device->w = (uint32_t)CGDisplayModeGetPixelWidth(mode);
            device->h = (uint32_t)CGDisplayModeGetPixelHeight(mode);
            CGDisplayModeRelease(mode);
        }
        bh_mac_copy_text(device->name, sizeof(device->name), [NSString stringWithFormat:@"Display %u", index + 1u]);
        bh_mac_copy_text(device->uid, sizeof(device->uid), [NSString stringWithFormat:@"display:%u", displays[index]]);
    }
    return count;
}

uint64_t bh_enum(uint32_t kind, BhDevice *out, size_t cap) {
    @autoreleasepool {
        switch (kind) {
            case BH_SRC_DISPLAY:
                return bh_mac_enum_displays(out, cap);
            case BH_SRC_WINDOW:
                return bh_mac_enum_windows(out, cap);
            case BH_SRC_APP:
                return bh_mac_enum_apps(out, cap);
            case BH_SRC_CAMERA:
                return bh_mac_enum_cameras(out, cap);
            case BH_MAC_ENUM_AUDIO_INPUT:
            case BH_MAC_ENUM_AUDIO_OUTPUT:
                return bh_mac_enum_audio(kind, out, cap);
            default:
                bh_common_set_error("unsupported enumeration kind");
                return 0u;
        }
    }
}

static uint32_t bh_mac_capture_permission(AVMediaType media, uint32_t request) {
    AVAuthorizationStatus status = [AVCaptureDevice authorizationStatusForMediaType:media];
    if (status == AVAuthorizationStatusNotDetermined && request != 0u) {
        [AVCaptureDevice requestAccessForMediaType:media completionHandler:^(BOOL granted) {
            bh_mac_push_event(BH_EV_PERMISSION, granted ? 1u : 0u, 0u, 0u, 0u);
        }];
    }
    return status == AVAuthorizationStatusAuthorized ? 1u : 0u;
}

uint32_t bh_permission(uint32_t kind, uint32_t request) {
    @autoreleasepool {
        switch (kind) {
            case BH_MAC_PERMISSION_SCREEN:
                if (CGPreflightScreenCaptureAccess()) {
                    return 1u;
                }
                return request != 0u && CGRequestScreenCaptureAccess() ? 1u : 0u;
            case BH_MAC_PERMISSION_MICROPHONE:
                return bh_mac_capture_permission(AVMediaTypeAudio, request);
            case BH_MAC_PERMISSION_CAMERA:
                return bh_mac_capture_permission(AVMediaTypeVideo, request);
            default:
                return 0u;
        }
    }
}

uint64_t bh_clock_open(uint32_t num, uint32_t den) {
    if (num == 0u || den == 0u) {
        bh_common_set_error("invalid clock rational");
        return 0u;
    }
    BhMacClock *clock = (BhMacClock *)calloc(1, sizeof(BhMacClock));
    if (clock == NULL) {
        return 0u;
    }
    clock->num = num;
    clock->den = den;
    clock->start_ns = bh_now_ns();
    clock->wake = dispatch_semaphore_create(0);
    atomic_store_explicit(&clock->demand, 1u, memory_order_relaxed);
    return (uint64_t)(uintptr_t)clock;
}

static bool bh_mac_clock_park(BhMacClock *clock) {
    if (atomic_load_explicit(&clock->demand, memory_order_acquire) != 0u) {
        return false;
    }
    while (dispatch_semaphore_wait(clock->wake, DISPATCH_TIME_NOW) == 0) {
    }
    if (atomic_load_explicit(&clock->demand, memory_order_acquire) != 0u) {
        return false;
    }
    bh_mac_wait_semaphore(clock->wake, BH_MAC_PARKED_WAIT_SECONDS);
    return true;
}

void bh_clock_wait(uint64_t clock_handle, BhTick *out) {
    if (clock_handle == 0u || out == NULL) {
        return;
    }
    BhMacClock *clock = (BhMacClock *)(uintptr_t)clock_handle;
    bool parked = bh_mac_clock_park(clock);
    uint64_t index = clock->index;
    uint64_t step_ns = (uint64_t)clock->den * BH_MAC_NS_PER_SECOND / (uint64_t)clock->num;
    uint64_t target = clock->start_ns + index * step_ns;
    uint64_t before = bh_now_ns();
    uint64_t behind = before > target + step_ns ? (before - target) / step_ns : 0u;
    index += behind;
    target += behind * step_ns;
    uint64_t missed = parked ? 0u : behind;
    bh_mac_sleep_until(target);
    out->index = index;
    out->target_ns = target;
    out->woke_ns = bh_now_ns();
    out->missed = (uint32_t)missed;
    out->flags = 0u;
    clock->index = index + 1u;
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
    BhMacClock *clock = (BhMacClock *)(uintptr_t)clock_handle;
    uint32_t previous = atomic_exchange_explicit(&clock->demand, consumers, memory_order_acq_rel);
    if (previous == 0u && consumers != 0u) {
        dispatch_semaphore_signal(clock->wake);
    }
    return 1u;
}

void bh_clock_close(uint64_t clock_handle) {
    if (clock_handle == 0u) {
        return;
    }
    BhMacClock *clock = (BhMacClock *)(uintptr_t)clock_handle;
    clock->wake = nil;
    free(clock);
}

uint64_t bh_vcam_open(const BhTargetDesc *desc) {
    (void)desc;
    bh_common_set_error("virtual camera is not implemented on the macOS host");
    return 0u;
}

void bh_vcam_close(uint64_t vcam) {
    (void)vcam;
}
