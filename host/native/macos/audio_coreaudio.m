#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreAudio/CoreAudio.h>
#include <stdlib.h>
#include <string.h>
#import "mac_internal.h"

#define BH_MAC_AUDIO_BUFFERS 4

static dispatch_semaphore_t bh_mac_audio_signal(void) {
    static dispatch_semaphore_t signal;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        signal = dispatch_semaphore_create(0);
    });
    return signal;
}

@interface BhMacAudioPort : NSObject {
@public
    uint64_t handle;
    uint32_t rate;
    uint32_t channels;
    AudioQueueRef queue;
    BhPcmRing ring;
    _Atomic int64_t firstSampleNs;
    _Atomic uint64_t capturedFrames;
    uint64_t readSamples;
}
- (void)close;
@end

@implementation BhMacAudioPort
- (void)close {
    if (queue != NULL) {
        AudioQueueStop(queue, true);
        AudioQueueDispose(queue, true);
        queue = NULL;
        bh_mac_activity_release();
    }
}

- (void)dealloc {
    [self close];
    bh_pcm_ring_free(&ring);
}
@end

static void bh_mac_audio_store(BhMacAudioPort *port, const float *pcm, uint64_t frames, bool timed, uint64_t pts_ns) {
    size_t samples = (size_t)frames * port->channels;
    uint64_t before = atomic_load_explicit(&port->capturedFrames, memory_order_relaxed);
    if (timed) {
        int64_t first = (int64_t)pts_ns - (int64_t)(before * BH_MAC_NS_PER_SECOND / port->rate);
        atomic_store_explicit(&port->firstSampleNs, first, memory_order_release);
    }
    size_t capacity = port->ring.capacity_mask + 1u;
    uint64_t w = atomic_load_explicit(&port->ring.write_pos, memory_order_relaxed);
    uint64_t r = atomic_load_explicit(&port->ring.read_pos, memory_order_acquire);
    size_t free_samples = capacity - (size_t)(w - r);
    size_t aligned_free = (free_samples / port->channels) * port->channels;
    size_t to_write = samples < aligned_free ? samples : aligned_free;
    if (to_write < samples) {
        atomic_fetch_add_explicit(&port->ring.dropped_samples, (uint64_t)(samples - to_write), memory_order_relaxed);
    }
    size_t written = bh_pcm_ring_write(&port->ring, pcm, to_write);
    atomic_store_explicit(&port->capturedFrames, before + written / port->channels, memory_order_relaxed);
    if (written / port->channels < frames) {
        bh_mac_push_event(BH_EV_XRUN, 0u, port->handle, frames - written / port->channels, 0u);
    }
    dispatch_semaphore_signal(bh_mac_audio_signal());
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
    AudioQueueEnqueueBuffer(queue, buffer, 0, NULL);
}

static size_t bh_mac_ring_capacity(uint32_t samples) {
    size_t capacity = 2u;
    while (capacity < samples) {
        capacity <<= 1;
    }
    return capacity;
}

uint64_t bh_mac_audio_open_passive(uint32_t rate, uint32_t channels) {
    if (rate == 0u || rate > 384000u || channels == 0u || channels > 8u) {
        return 0u;
    }
    BhMacAudioPort *port = [[BhMacAudioPort alloc] init];
    port->rate = rate;
    port->channels = channels;
    if (!bh_pcm_ring_init(&port->ring, bh_mac_ring_capacity(rate * channels))) {
        bh_common_set_error("cannot allocate the PCM ring");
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

uint64_t bh_audio_open(const BhAudioDesc *desc, const uint8_t *device_uid, size_t uid_len) {
    @autoreleasepool {
        if (desc == NULL || desc->kind != BH_AUDIO_CAPTURE || desc->rate == 0u || desc->channels == 0u
            || desc->channels > 8u) {
            bh_common_set_error("macOS host currently opens audio capture ports only");
            return 0u;
        }
        if ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio] != AVAuthorizationStatusAuthorized) {
            bh_common_set_error("microphone permission is not granted");
            bh_mac_push_event(BH_EV_PERMISSION, 0u, 0u, BH_MAC_PERMISSION_MICROPHONE, 0u);
            return 0u;
        }
        BhMacAudioPort *port = [[BhMacAudioPort alloc] init];
        port->rate = desc->rate;
        port->channels = desc->channels;
        if (!bh_pcm_ring_init(&port->ring, bh_mac_ring_capacity(desc->rate * desc->channels))) {
            bh_common_set_error("cannot allocate the PCM ring");
            return 0u;
        }
        AudioStreamBasicDescription format = {
            .mSampleRate = desc->rate,
            .mFormatID = kAudioFormatLinearPCM,
            .mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            .mBytesPerPacket = (UInt32)sizeof(float) * desc->channels,
            .mFramesPerPacket = 1,
            .mBytesPerFrame = (UInt32)sizeof(float) * desc->channels,
            .mChannelsPerFrame = desc->channels,
            .mBitsPerChannel = 32
        };
        if (AudioQueueNewInput(&format, bh_mac_audio_captured, (__bridge void *)port, NULL, NULL, 0, &port->queue) != noErr) {
            bh_common_set_error("CoreAudio cannot create an input queue");
            return 0u;
        }
        bh_mac_activity_retain();
        if (uid_len > 0u && device_uid != NULL) {
            NSString *uid = [[NSString alloc] initWithBytes:device_uid length:uid_len encoding:NSUTF8StringEncoding];
            CFStringRef value = (__bridge CFStringRef)uid;
            if (uid == nil
                || AudioQueueSetProperty(port->queue, kAudioQueueProperty_CurrentDevice, &value, sizeof(value)) != noErr) {
                bh_common_set_error("unknown audio input device");
                [port close];
                return 0u;
            }
        }
        uint32_t quantum = desc->quantum != 0u ? desc->quantum : desc->rate / 100u;
        UInt32 buffer_bytes = quantum * desc->channels * (UInt32)sizeof(float);
        for (int index = 0; index < BH_MAC_AUDIO_BUFFERS; ++index) {
            AudioQueueBufferRef buffer = NULL;
            if (AudioQueueAllocateBuffer(port->queue, buffer_bytes, &buffer) == noErr) {
                AudioQueueEnqueueBuffer(port->queue, buffer, 0, NULL);
            }
        }
        port->handle = bh_mac_register(port);
        if (AudioQueueStart(port->queue, NULL) != noErr) {
            bh_common_set_error("CoreAudio cannot start the input queue");
            bh_mac_unregister(port->handle);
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
        size_t read = bh_pcm_ring_read(&capture->ring, pcm, cap_samples - cap_samples % capture->channels);
        if (stamp != NULL) {
            uint64_t frames_before = capture->readSamples / capture->channels;
            stamp->pts_ns = (uint64_t)(atomic_load_explicit(&capture->firstSampleNs, memory_order_acquire)
                + (int64_t)(frames_before * BH_MAC_NS_PER_SECOND / capture->rate));
            stamp->frames_total = frames_before + read / capture->channels;
            stamp->rate = capture->rate;
            stamp->dropped = (uint32_t)(atomic_load_explicit(&capture->ring.dropped_samples, memory_order_relaxed) / capture->channels);
        }
        capture->readSamples += read;
        return read;
    }
}

uint64_t bh_audio_write(uint64_t port, const float *pcm, size_t samples, uint64_t pts_ns) {
    (void)port;
    (void)pcm;
    (void)samples;
    (void)pts_ns;
    bh_common_set_error("audio render ports are not implemented on the macOS host");
    return 0u;
}

uint32_t bh_audio_wait(uint64_t deadline_ns) {
    uint64_t now = bh_now_ns();
    if (deadline_ns <= now) {
        return 1u;
    }
    if (bh_mac_objects(BhMacAudioPort.class).count == 0u) {
        bh_mac_sleep_until(deadline_ns);
    } else {
        bh_mac_wait_semaphore(bh_mac_audio_signal(), (double)(deadline_ns - now) / 1e9);
    }
    return 1u;
}

void bh_audio_close(uint64_t port) {
    @autoreleasepool {
        BhMacAudioPort *capture = bh_mac_lookup(port, BhMacAudioPort.class);
        if (capture != nil) {
            bh_mac_unregister(port);
            [capture close];
        }
    }
}

void bh_mac_audio_close_all(void) {
    for (BhMacAudioPort *port in bh_mac_objects(BhMacAudioPort.class)) {
        bh_audio_close(port->handle);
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
