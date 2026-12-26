#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreAudio/CoreAudio.h>
#include <os/lock.h>
#include <string.h>
#import "mac_internal.h"

#define BH_MAC_AUDIO_BUFFERS 4
#define BH_MAC_AUDIO_RENDER_BUFFERS 3
#define BH_MAC_AUDIO_RATE_MIN 100u
#define BH_MAC_AUDIO_RATE_MAX 384000u
#define BH_MAC_AUDIO_CHANNELS_MAX 8u
#define BH_MAC_AUDIO_PACED_LEAD_NS 5000000ll

typedef struct BhMacPlayback {
    uint64_t hostNs;
    uint64_t mediaNs;
    double speed;
    uint64_t firstFrame;
    uint64_t discards;
    uint64_t finalFrame;
} BhMacPlayback;

static _Atomic uint32_t g_audio_wake_pending;

static dispatch_semaphore_t bh_mac_audio_signal(void) {
    static dispatch_semaphore_t signal;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        signal = dispatch_semaphore_create(0);
    });
    return signal;
}

static void bh_mac_dispose_queue(AudioQueueRef queue) {
    if (queue != NULL) {
        AudioQueueStop(queue, true);
        AudioQueueDispose(queue, true);
        bh_mac_activity_release();
    }
}

@interface BhMacAudioPort : NSObject {
@public
    uint64_t handle;
    uint32_t rate;
    uint32_t channels;
    AudioQueueRef queue;
    BhPcmRing ring;
    os_unfair_lock anchorLock;
    uint64_t anchorFrame;
    uint64_t anchorNs;
    BhMacPlayback playback;
    double playedFraction;
    uint64_t appliedDiscards;
    _Atomic uint32_t paced;
    uint64_t capturedFrames;
    uint64_t readSamples;
    BhMacStop stopCapture;
    _Atomic uint32_t closed;
}
- (BOOL)adoptStop:(BhMacStop)stop;
- (BOOL)startRegistered;
- (void)close;
@end

@implementation BhMacAudioPort
- (BOOL)adoptStop:(BhMacStop)stop {
    @synchronized(self) {
        if (atomic_load(&closed) != 0u) {
            return NO;
        }
        stopCapture = stop;
        bh_mac_activity_retain();
        return YES;
    }
}

- (BOOL)startRegistered {
    @synchronized(self) {
        handle = bh_mac_register(self);
        if (AudioQueueStart(queue, NULL) == noErr) {
            return YES;
        }
    }
    bh_mac_unregister(handle);
    return NO;
}

- (void)close {
    AudioQueueRef disposed = NULL;
    BhMacStop stop = nil;
    @synchronized(self) {
        atomic_store(&closed, 1u);
        disposed = queue;
        queue = NULL;
        stop = stopCapture;
        stopCapture = nil;
    }
    bh_mac_dispose_queue(disposed);
    if (stop != nil) {
        stop();
        bh_mac_activity_release();
    }
}

- (void)dealloc {
    [self close];
    bh_pcm_ring_free(&ring);
}
@end

@interface BhMacAudioOutput : NSObject {
@public
    uint64_t handle;
    uint32_t channels;
    AudioQueueRef queue;
    BhPcmRing ring;
    _Atomic uint32_t closed;
}
- (BOOL)startRegistered;
- (void)close;
@end

@implementation BhMacAudioOutput
- (BOOL)startRegistered {
    @synchronized(self) {
        handle = bh_mac_register(self);
        if (AudioQueueStart(queue, NULL) == noErr) {
            return YES;
        }
    }
    bh_mac_unregister(handle);
    return NO;
}

- (void)close {
    AudioQueueRef disposed = NULL;
    @synchronized(self) {
        atomic_store(&closed, 1u);
        disposed = queue;
        queue = NULL;
    }
    bh_mac_dispose_queue(disposed);
}

- (void)dealloc {
    [self close];
    bh_pcm_ring_free(&ring);
}
@end

static uint64_t bh_mac_frames_to_ns(uint64_t frames, uint32_t rate) {
    return (uint64_t)((__uint128_t)frames * BH_MAC_NS_PER_SECOND / rate);
}

static uint64_t bh_mac_audio_frame_ns(BhMacAudioPort *port, uint64_t frame) {
    os_unfair_lock_lock(&port->anchorLock);
    uint64_t anchor_frame = port->anchorFrame;
    uint64_t anchor_ns = port->anchorNs;
    os_unfair_lock_unlock(&port->anchorLock);
    if (frame >= anchor_frame) {
        return anchor_ns + bh_mac_frames_to_ns(frame - anchor_frame, port->rate);
    }
    uint64_t earlier = bh_mac_frames_to_ns(anchor_frame - frame, port->rate);
    return anchor_ns > earlier ? anchor_ns - earlier : 0u;
}

static void bh_mac_audio_store(BhMacAudioPort *port, const float *pcm, uint64_t frames, bool timed, uint64_t pts_ns) {
    size_t samples = (size_t)frames * port->channels;
    size_t capacity = port->ring.capacity_mask + 1u;
    uint64_t w = atomic_load_explicit(&port->ring.write_pos, memory_order_relaxed);
    uint64_t r = atomic_load_explicit(&port->ring.read_pos, memory_order_acquire);
    size_t free_samples = capacity - (size_t)(w - r);
    size_t aligned_free = (free_samples / port->channels) * port->channels;
    size_t to_write = samples < aligned_free ? samples : aligned_free;
    if (timed && to_write > 0u) {
        os_unfair_lock_lock(&port->anchorLock);
        port->anchorFrame = port->capturedFrames;
        port->anchorNs = pts_ns;
        os_unfair_lock_unlock(&port->anchorLock);
    }
    if (to_write < samples) {
        atomic_fetch_add_explicit(&port->ring.dropped_samples, (uint64_t)(samples - to_write), memory_order_relaxed);
    }
    size_t written = bh_pcm_ring_write(&port->ring, pcm, to_write);
    port->capturedFrames += written / port->channels;
    if (written / port->channels < frames) {
        bh_mac_push_event(BH_EV_XRUN, 0u, port->handle, frames - written / port->channels, 0u);
    }
}

static void bh_mac_audio_requeue(AudioQueueRef queue, AudioQueueBufferRef buffer, _Atomic uint32_t *closed, uint64_t handle) {
    OSStatus status = AudioQueueEnqueueBuffer(queue, buffer, 0, NULL);
    if (status != noErr && atomic_load(closed) == 0u) {
        bh_mac_push_event(BH_EV_DEVICE_CHANGE, (uint32_t)status, handle, 0u, 0u);
    }
}

static void bh_mac_audio_captured(
    void *context,
    AudioQueueRef queue,
    AudioQueueBufferRef buffer,
    const AudioTimeStamp *start,
    UInt32 packet_count,
    const AudioStreamPacketDescription *packets
) {
    (void)packets;
    BhMacAudioPort *port = (__bridge BhMacAudioPort *)context;
    uint64_t frames = buffer->mAudioDataByteSize / sizeof(float) / port->channels;
    bool timed = (start->mFlags & kAudioTimeStampHostTimeValid) != 0 && packet_count > 0u;
    bh_mac_audio_store(port, (const float *)buffer->mAudioData, frames, timed,
                       timed ? bh_mac_host_time_to_ns(start->mHostTime) : 0u);
    bh_mac_audio_requeue(queue, buffer, &port->closed, port->handle);
}

static bool bh_mac_audio_format_valid(uint32_t rate, uint32_t channels) {
    return rate >= BH_MAC_AUDIO_RATE_MIN && rate <= BH_MAC_AUDIO_RATE_MAX && channels != 0u
        && channels <= BH_MAC_AUDIO_CHANNELS_MAX;
}

static UInt32 bh_mac_audio_buffer_bytes(const BhAudioDesc *desc) {
    uint32_t quantum = desc->quantum != 0u ? desc->quantum : desc->rate / 100u;
    if (quantum == 0u || quantum > desc->rate) {
        bh_common_set_error("audio quantum must be at most one second");
        return 0u;
    }
    return quantum * desc->channels * (UInt32)sizeof(float);
}

static size_t bh_mac_ring_capacity(uint32_t samples) {
    size_t capacity = 2u;
    while (capacity < samples) {
        capacity <<= 1;
    }
    return capacity;
}

static BhMacAudioPort *bh_mac_audio_new_port(uint32_t rate, uint32_t channels) {
    BhMacAudioPort *port = [[BhMacAudioPort alloc] init];
    port->rate = rate;
    port->channels = channels;
    port->anchorLock = OS_UNFAIR_LOCK_INIT;
    if (!bh_pcm_ring_init(&port->ring, bh_mac_ring_capacity(rate * channels))) {
        bh_common_set_error("cannot allocate the PCM ring");
        return nil;
    }
    return port;
}

uint64_t bh_mac_audio_open_passive(uint32_t rate, uint32_t channels) {
    BhMacAudioPort *port = bh_mac_audio_format_valid(rate, channels) ? bh_mac_audio_new_port(rate, channels) : nil;
    if (port == nil) {
        return 0u;
    }
    port->handle = bh_mac_register(port);
    return port->handle;
}

void bh_mac_audio_feed_passive(uint64_t port_handle, const float *pcm, size_t frames, uint32_t channels, uint64_t pts_ns) {
    BhMacAudioPort *port = bh_mac_lookup(port_handle, BhMacAudioPort.class);
    if (port == nil || port->queue != NULL || port->channels != channels || pcm == NULL || frames == 0u) {
        return;
    }
    bh_mac_audio_store(port, pcm, frames, true, pts_ns);
}

void bh_mac_audio_pace_passive(uint64_t port_handle, uint64_t host_ns, uint64_t media_ns, double speed, bool discard) {
    BhMacAudioPort *port = bh_mac_lookup(port_handle, BhMacAudioPort.class);
    if (port == nil) {
        return;
    }
    os_unfair_lock_lock(&port->anchorLock);
    port->playback = (BhMacPlayback){
        .hostNs = host_ns,
        .mediaNs = media_ns,
        .speed = speed,
        .firstFrame = discard ? port->capturedFrames : port->playback.firstFrame,
        .discards = port->playback.discards + (discard ? 1u : 0u),
        .finalFrame = port->playback.finalFrame
    };
    os_unfair_lock_unlock(&port->anchorLock);
    atomic_store_explicit(&port->paced, 1u, memory_order_release);
}

void bh_mac_audio_finish_passive(uint64_t port_handle) {
    BhMacAudioPort *port = bh_mac_lookup(port_handle, BhMacAudioPort.class);
    if (port == nil) {
        return;
    }
    os_unfair_lock_lock(&port->anchorLock);
    port->playback.finalFrame = port->capturedFrames;
    os_unfair_lock_unlock(&port->anchorLock);
}

static size_t bh_mac_audio_read_paced(BhMacAudioPort *port, float *pcm, size_t capacity, uint64_t *first_ns) {
    uint64_t now = bh_now_ns();
    os_unfair_lock_lock(&port->anchorLock);
    BhMacPlayback playback = port->playback;
    uint64_t anchor_frame = port->anchorFrame;
    uint64_t anchor_ns = port->anchorNs;
    os_unfair_lock_unlock(&port->anchorLock);
    uint32_t channels = port->channels;
    size_t mask = port->ring.capacity_mask;
    const float *ring = port->ring.samples;
    uint64_t written = atomic_load_explicit(&port->ring.write_pos, memory_order_acquire) / channels;
    uint64_t start = atomic_load_explicit(&port->ring.read_pos, memory_order_relaxed) / channels;
    if (port->appliedDiscards != playback.discards) {
        start = MAX(start, playback.firstFrame);
        port->appliedDiscards = playback.discards;
        port->playedFraction = 0.0;
    }
    bool ends_here = playback.speed == 1.0 || playback.finalFrame == written;
    double elapsed_ns = (double)((int64_t)(now - playback.hostNs) + BH_MAC_AUDIO_PACED_LEAD_NS) * playback.speed;
    double due_ns = elapsed_ns + (double)((int64_t)(playback.mediaNs - anchor_ns));
    double due = (double)((int64_t)(anchor_frame - start)) + due_ns * port->rate / (double)BH_MAC_NS_PER_SECOND;
    double limit = MIN(due, (double)(written - start) - (ends_here ? 0.0 : 1.0));
    double position = playback.speed == 1.0 ? 0.0 : port->playedFraction;
    *first_ns = now;
    if (playback.speed > 0.0 && position < limit) {
        double late_ns = (due - position) / playback.speed * (double)BH_MAC_NS_PER_SECOND / port->rate;
        *first_ns = now + BH_MAC_AUDIO_PACED_LEAD_NS - (uint64_t)MIN(late_ns, (double)now);
    }
    size_t frames = 0u;
    for (; playback.speed > 0.0 && frames < capacity / channels && position < limit; position += playback.speed, ++frames) {
        uint64_t frame = start + (uint64_t)position;
        uint64_t next = MIN(frame + 1u, written - 1u);
        float mix = (float)(position - (double)(uint64_t)position);
        for (uint32_t channel = 0; channel < channels; ++channel) {
            float here = ring[(frame * channels + channel) & mask];
            float there = ring[(next * channels + channel) & mask];
            pcm[frames * channels + channel] = here + (there - here) * mix;
        }
    }
    uint64_t consumed = MIN((uint64_t)position, written - start);
    port->playedFraction = position - (double)consumed;
    atomic_store_explicit(&port->ring.read_pos, (start + consumed) * channels, memory_order_release);
    return frames * channels;
}

static AudioStreamBasicDescription bh_mac_float_format(uint32_t rate, uint32_t channels) {
    return (AudioStreamBasicDescription){
        .mSampleRate = rate,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
        .mBytesPerPacket = (UInt32)sizeof(float) * channels,
        .mFramesPerPacket = 1,
        .mBytesPerFrame = (UInt32)sizeof(float) * channels,
        .mChannelsPerFrame = channels,
        .mBitsPerChannel = 32
    };
}

static bool bh_mac_select_device(AudioQueueRef queue, const uint8_t *device_uid, size_t uid_len) {
    if (uid_len == 0u || device_uid == NULL) {
        return true;
    }
    NSString *uid = [[NSString alloc] initWithBytes:device_uid length:uid_len encoding:NSUTF8StringEncoding];
    if (uid == nil) {
        return false;
    }
    CFStringRef value = (CFStringRef)CFBridgingRetain(uid);
    OSStatus status = AudioQueueSetProperty(queue, kAudioQueueProperty_CurrentDevice, &value, sizeof(value));
    CFRelease(value);
    return status == noErr;
}

static void bh_mac_audio_fill(BhMacAudioOutput *output, AudioQueueBufferRef buffer) {
    size_t capacity = buffer->mAudioDataBytesCapacity / sizeof(float);
    capacity -= capacity % output->channels;
    float *samples = buffer->mAudioData;
    size_t filled = bh_pcm_ring_read(&output->ring, samples, capacity);
    memset(samples + filled, 0, (capacity - filled) * sizeof(float));
    buffer->mAudioDataByteSize = (UInt32)(capacity * sizeof(float));
}

static void bh_mac_audio_render(void *context, AudioQueueRef queue, AudioQueueBufferRef buffer) {
    BhMacAudioOutput *output = (__bridge BhMacAudioOutput *)context;
    bh_mac_audio_fill(output, buffer);
    bh_mac_audio_requeue(queue, buffer, &output->closed, output->handle);
}

static uint64_t bh_mac_audio_open_output(const BhAudioDesc *desc, const uint8_t *device_uid, size_t uid_len) {
    UInt32 buffer_bytes = bh_mac_audio_buffer_bytes(desc);
    if (buffer_bytes == 0u) {
        return 0u;
    }
    BhMacAudioOutput *output = [[BhMacAudioOutput alloc] init];
    output->channels = desc->channels;
    uint32_t ring_samples = MAX(desc->rate / 4u * desc->channels, buffer_bytes / (uint32_t)sizeof(float));
    if (!bh_pcm_ring_init(&output->ring, bh_mac_ring_capacity(ring_samples))) {
        bh_common_set_error("cannot allocate the PCM ring");
        return 0u;
    }
    AudioStreamBasicDescription format = bh_mac_float_format(desc->rate, desc->channels);
    if (AudioQueueNewOutput(&format, bh_mac_audio_render, (__bridge void *)output, NULL, NULL, 0, &output->queue) != noErr) {
        bh_common_set_error("CoreAudio cannot create an output queue");
        return 0u;
    }
    bh_mac_activity_retain();
    if (!bh_mac_select_device(output->queue, device_uid, uid_len)) {
        bh_common_set_error("unknown audio output device");
        [output close];
        return 0u;
    }
    uint32_t queued = 0u;
    for (int index = 0; index < BH_MAC_AUDIO_RENDER_BUFFERS; ++index) {
        AudioQueueBufferRef buffer = NULL;
        if (AudioQueueAllocateBuffer(output->queue, buffer_bytes, &buffer) == noErr) {
            bh_mac_audio_fill(output, buffer);
            queued += AudioQueueEnqueueBuffer(output->queue, buffer, 0, NULL) == noErr ? 1u : 0u;
        }
    }
    if (queued == 0u || ![output startRegistered]) {
        bh_common_set_error("CoreAudio cannot start the output queue");
        [output close];
        return 0u;
    }
    return output->handle;
}

static uint64_t bh_mac_audio_open_system(const BhAudioDesc *desc) {
    pid_t application = desc->kind == BH_AUDIO_APP_TAP ? (pid_t)desc->app : 0;
    if (desc->kind == BH_AUDIO_APP_TAP && application == 0) {
        bh_common_set_error("application audio needs a process id");
        return 0u;
    }
    uint64_t handle = bh_mac_audio_open_passive(desc->rate, desc->channels);
    BhMacAudioPort *port = bh_mac_lookup(handle, BhMacAudioPort.class);
    if (port == nil) {
        return 0u;
    }
    __weak BhMacAudioPort *receiver = port;
    BhMacStop stop = bh_mac_capture_audio(handle, application, desc->rate, desc->channels,
                                          ^(const float *pcm, size_t frames, uint64_t pts_ns) {
        BhMacAudioPort *target = receiver;
        if (target != nil) {
            bh_mac_audio_store(target, pcm, frames, true, pts_ns);
        }
    });
    if (stop == nil) {
        bh_mac_unregister(handle);
        return 0u;
    }
    if (![port adoptStop:stop]) {
        stop();
        bh_common_set_error("audio port was closed while it was opening");
        return 0u;
    }
    return handle;
}

uint64_t bh_audio_open(const BhAudioDesc *desc, const uint8_t *device_uid, size_t uid_len) {
    @autoreleasepool {
        if (desc == NULL || !bh_mac_audio_format_valid(desc->rate, desc->channels)
            || desc->kind < BH_AUDIO_CAPTURE || desc->kind > BH_AUDIO_RENDER) {
            bh_common_set_error("invalid audio port descriptor");
            return 0u;
        }
        if (desc->kind == BH_AUDIO_RENDER) {
            return bh_mac_audio_open_output(desc, device_uid, uid_len);
        }
        if (desc->kind != BH_AUDIO_CAPTURE) {
            return bh_mac_audio_open_system(desc);
        }
        if ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] != AVAuthorizationStatusAuthorized) {
            bh_common_set_error("microphone permission is not granted");
            bh_mac_push_event(BH_EV_PERMISSION, 0u, 0u, BH_MAC_PERMISSION_MICROPHONE, 0u);
            return 0u;
        }
        UInt32 buffer_bytes = bh_mac_audio_buffer_bytes(desc);
        BhMacAudioPort *port = buffer_bytes != 0u ? bh_mac_audio_new_port(desc->rate, desc->channels) : nil;
        if (port == nil) {
            return 0u;
        }
        AudioStreamBasicDescription format = bh_mac_float_format(desc->rate, desc->channels);
        if (AudioQueueNewInput(&format, bh_mac_audio_captured, (__bridge void *)port, NULL, NULL, 0, &port->queue) != noErr) {
            bh_common_set_error("CoreAudio cannot create an input queue");
            return 0u;
        }
        bh_mac_activity_retain();
        if (!bh_mac_select_device(port->queue, device_uid, uid_len)) {
            bh_common_set_error("unknown audio input device");
            [port close];
            return 0u;
        }
        uint32_t queued = 0u;
        for (int index = 0; index < BH_MAC_AUDIO_BUFFERS; ++index) {
            AudioQueueBufferRef buffer = NULL;
            if (AudioQueueAllocateBuffer(port->queue, buffer_bytes, &buffer) == noErr) {
                queued += AudioQueueEnqueueBuffer(port->queue, buffer, 0, NULL) == noErr ? 1u : 0u;
            }
        }
        if (queued == 0u || ![port startRegistered]) {
            bh_common_set_error("CoreAudio cannot start the input queue");
            [port close];
            return 0u;
        }
        return port->handle;
    }
}

uint64_t bh_audio_read(uint64_t port, float *pcm, size_t cap_samples, BhAudioStamp *stamp) {
    @autoreleasepool {
        if (stamp != NULL) {
            memset(stamp, 0, sizeof(*stamp));
        }
        BhMacAudioPort *capture = bh_mac_lookup(port, BhMacAudioPort.class);
        if (capture == nil || pcm == NULL) {
            return 0u;
        }
        size_t capacity = cap_samples - cap_samples % capture->channels;
        uint64_t frames_before = capture->readSamples / capture->channels;
        uint64_t first_ns = 0u;
        bool paced = atomic_load_explicit(&capture->paced, memory_order_acquire) != 0u;
        size_t read = paced ? bh_mac_audio_read_paced(capture, pcm, capacity, &first_ns)
                            : bh_pcm_ring_read(&capture->ring, pcm, capacity);
        if (stamp != NULL) {
            stamp->pts_ns = paced ? first_ns : bh_mac_audio_frame_ns(capture, frames_before);
            stamp->frames_total = frames_before + read / capture->channels;
            stamp->rate = capture->rate;
            stamp->dropped = (uint32_t)(atomic_load_explicit(&capture->ring.dropped_samples, memory_order_relaxed) / capture->channels);
        }
        capture->readSamples += read;
        return read;
    }
}

uint64_t bh_audio_write(uint64_t port, const float *pcm, size_t samples, uint64_t pts_ns) {
    (void)pts_ns;
    @autoreleasepool {
        BhMacAudioOutput *output = bh_mac_lookup(port, BhMacAudioOutput.class);
        if (output == nil || pcm == NULL) {
            bh_common_set_error("audio write needs a render port");
            return 0u;
        }
        uint64_t written = atomic_load_explicit(&output->ring.write_pos, memory_order_relaxed);
        uint64_t played = atomic_load_explicit(&output->ring.read_pos, memory_order_acquire);
        size_t space = output->ring.capacity_mask + 1u - (size_t)(written - played);
        size_t accepted = MIN(samples, space);
        accepted -= accepted % output->channels;
        return bh_pcm_ring_write(&output->ring, pcm, accepted);
    }
}

uint32_t bh_audio_wait(uint64_t deadline_ns) {
    uint64_t now = bh_now_ns();
    if (deadline_ns <= now) {
        return 1u;
    }
    if (bh_mac_wait_semaphore(bh_mac_audio_signal(), (double)(deadline_ns - now) / 1e9)) {
        atomic_exchange_explicit(&g_audio_wake_pending, 0u, memory_order_acq_rel);
    }
    return 1u;
}

void bh_audio_wake(void) {
    if (atomic_exchange_explicit(&g_audio_wake_pending, 1u, memory_order_acq_rel) == 0u) {
        dispatch_semaphore_signal(bh_mac_audio_signal());
    }
}

void bh_audio_close(uint64_t port) {
    @autoreleasepool {
        [(BhMacAudioPort *)bh_mac_claim(port, BhMacAudioPort.class) close];
        [(BhMacAudioOutput *)bh_mac_claim(port, BhMacAudioOutput.class) close];
    }
}

void bh_mac_audio_close_all(void) {
    for (BhMacAudioPort *port in bh_mac_objects(BhMacAudioPort.class)) {
        bh_audio_close(port->handle);
    }
    for (BhMacAudioOutput *output in bh_mac_objects(BhMacAudioOutput.class)) {
        bh_audio_close(output->handle);
    }
}

static NSString *bh_mac_device_string(AudioObjectID device, AudioObjectPropertySelector selector) {
    AudioObjectPropertyAddress address = {selector, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    CFStringRef value = NULL;
    UInt32 size = sizeof(value);
    if (AudioObjectGetPropertyData(device, &address, 0, NULL, &size, &value) != noErr || value == NULL) {
        return @"";
    }
    return (__bridge_transfer NSString *)value;
}

uint64_t bh_mac_enum_audio(uint32_t kind, BhDevice *out, size_t cap) {
    AudioObjectPropertyAddress address = {
        kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
    };
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &address, 0, NULL, &size) != noErr) {
        return 0u;
    }
    NSMutableData *storage = [NSMutableData dataWithLength:size];
    AudioObjectID *devices = storage.mutableBytes;
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, 0, NULL, &size, devices) != noErr) {
        return 0u;
    }
    AudioObjectPropertyScope scope =
        kind == BH_MAC_ENUM_AUDIO_INPUT ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput;
    uint64_t count = 0;
    for (UInt32 index = 0; index < size / sizeof(AudioObjectID); ++index) {
        AudioObjectPropertyAddress streams = {kAudioDevicePropertyStreams, scope, kAudioObjectPropertyElementMain};
        UInt32 stream_bytes = 0;
        if (AudioObjectGetPropertyDataSize(devices[index], &streams, 0, NULL, &stream_bytes) != noErr || stream_bytes == 0u) {
            continue;
        }
        if (out != NULL && count < cap) {
            BhDevice *device = &out[count];
            memset(device, 0, sizeof(*device));
            device->id = devices[index];
            device->kind = kind;
            bh_mac_copy_text(device->name, sizeof(device->name),
                             bh_mac_device_string(devices[index], kAudioObjectPropertyName));
            bh_mac_copy_text(device->uid, sizeof(device->uid),
                             bh_mac_device_string(devices[index], kAudioDevicePropertyDeviceUID));
        }
        count += 1u;
    }
    return count;
}
