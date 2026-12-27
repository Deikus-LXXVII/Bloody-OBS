#import <AudioToolbox/AudioToolbox.h>
#import <VideoToolbox/VideoToolbox.h>
#include <os/lock.h>
#include <stdlib.h>
#include <string.h>
#import "mac_internal.h"

#define BH_MAC_MAX_ENCODERS 32u
#define BH_MAC_PACKET_SLOTS 1024u
#define BH_MAC_AAC_FRAMES 1024u
#define BH_MAC_AAC_NEEDS_INPUT 0x6d6f7265
#define BH_MAC_CLOSE_GPU_WAIT_SECONDS 5
#define BH_MAC_FEWEST_ENCODE_BUFFERS 12u
#define BH_MAC_LARGEST_ENCODE_BACKLOG_BYTES (256ull * 1024ull * 1024ull)
#define BH_MAC_ENCODE_BACKLOGS_PER_SECOND 2u
#define BH_MAC_EVERY_WAITER UINT32_MAX
#define BH_MAC_MAX_BITRATE_KBPS ((uint64_t)INT32_MAX / 1000u)

typedef struct BhMacPacketSlot {
    BhPacket head;
    uint8_t *data;
} BhMacPacketSlot;

@interface BhMacPacketWaiter : NSObject {
@public
    uint32_t queueMask;
    dispatch_semaphore_t arrival;
}
@end

@implementation BhMacPacketWaiter
@end

static os_unfair_lock g_waiter_lock = OS_UNFAIR_LOCK_INIT;
static NSMutableArray<BhMacPacketWaiter *> *g_waiters;
static _Atomic uint32_t g_wake_pending;

static void bh_mac_signal_waiters(uint32_t queue_mask) {
    os_unfair_lock_lock(&g_waiter_lock);
    for (BhMacPacketWaiter *waiter in g_waiters) {
        if ((waiter->queueMask & queue_mask) != 0u || queue_mask == BH_MAC_EVERY_WAITER) {
            dispatch_semaphore_signal(waiter->arrival);
        }
    }
    os_unfair_lock_unlock(&g_waiter_lock);
}

static BhMacPacketWaiter *bh_mac_add_waiter(uint32_t queue_mask) {
    BhMacPacketWaiter *waiter = [[BhMacPacketWaiter alloc] init];
    waiter->queueMask = queue_mask;
    waiter->arrival = dispatch_semaphore_create(0);
    os_unfair_lock_lock(&g_waiter_lock);
    g_waiters = g_waiters ?: [NSMutableArray array];
    [g_waiters addObject:waiter];
    os_unfair_lock_unlock(&g_waiter_lock);
    return waiter;
}

static void bh_mac_remove_waiter(BhMacPacketWaiter *waiter) {
    os_unfair_lock_lock(&g_waiter_lock);
    [g_waiters removeObjectIdenticalTo:waiter];
    os_unfair_lock_unlock(&g_waiter_lock);
}

@interface BhMacPacketRing : NSObject {
@public
    uint32_t queue;
    uint32_t codec;
    uint64_t encoder;
    _Atomic uint32_t closed;
    _Atomic uint64_t head;
    _Atomic uint64_t tail;
    BhMacPacketSlot slots[BH_MAC_PACKET_SLOTS];
}
@end

@implementation BhMacPacketRing
- (void)pushPacket:(BhPacket)packet data:(uint8_t *)data {
    uint64_t write = atomic_load_explicit(&tail, memory_order_relaxed);
    uint64_t read = atomic_load_explicit(&head, memory_order_acquire);
    if (write - read >= BH_MAC_PACKET_SLOTS) {
        free(data);
        bh_mac_push_event(BH_EV_XRUN, 0u, packet.encoder, 1u, 0u);
        return;
    }
    BhMacPacketSlot *slot = &slots[write % BH_MAC_PACKET_SLOTS];
    slot->head = packet;
    slot->data = data;
    atomic_store_explicit(&tail, write + 1u, memory_order_release);
    bh_mac_signal_waiters(1u << queue);
}

- (BhMacPacketSlot *)front {
    uint64_t read = atomic_load_explicit(&head, memory_order_relaxed);
    if (read == atomic_load_explicit(&tail, memory_order_acquire)) {
        return NULL;
    }
    return &slots[read % BH_MAC_PACKET_SLOTS];
}

- (void)pop {
    uint64_t read = atomic_load_explicit(&head, memory_order_relaxed);
    free(slots[read % BH_MAC_PACKET_SLOTS].data);
    slots[read % BH_MAC_PACKET_SLOTS].data = NULL;
    atomic_store_explicit(&head, read + 1u, memory_order_release);
}

- (void)dealloc {
    while ([self front] != NULL) {
        [self pop];
    }
}
@end

static os_unfair_lock g_ring_lock = OS_UNFAIR_LOCK_INIT;
static BhMacPacketRing *g_rings[BH_MAC_MAX_ENCODERS];

static BhMacPacketRing *bh_mac_ring_open(uint32_t queue) {
    if (queue >= BH_MAC_MAX_PACKET_QUEUES) {
        bh_common_set_error("packet queue index out of range");
        return nil;
    }
    BhMacPacketRing *ring = [[BhMacPacketRing alloc] init];
    ring->queue = queue;
    bool placed = false;
    os_unfair_lock_lock(&g_ring_lock);
    for (uint32_t index = 0; index < BH_MAC_MAX_ENCODERS; ++index) {
        BhMacPacketRing *existing = g_rings[index];
        if (existing == nil || (atomic_load_explicit(&existing->closed, memory_order_acquire) != 0u && [existing front] == NULL)) {
            g_rings[index] = ring;
            placed = true;
            break;
        }
    }
    os_unfair_lock_unlock(&g_ring_lock);
    if (!placed) {
        bh_common_set_error("too many open encoders");
        return nil;
    }
    return ring;
}

static BhMacPacketRing *bh_mac_earliest_ring(uint32_t queue) {
    BhMacPacketRing *earliest = nil;
    int64_t earliest_dts = INT64_MAX;
    for (uint32_t index = 0; index < BH_MAC_MAX_ENCODERS; ++index) {
        BhMacPacketRing *ring = g_rings[index];
        if (ring == nil || ring->queue != queue) {
            continue;
        }
        BhMacPacketSlot *slot = [ring front];
        if (slot != NULL && slot->head.dts_ns < earliest_dts) {
            earliest = ring;
            earliest_dts = slot->head.dts_ns;
        }
    }
    return earliest;
}

uint64_t bh_packets_read(uint32_t queue, BhPacket *heads, size_t cap_heads, uint8_t *bytes, size_t cap_bytes) {
    if (queue >= BH_MAC_MAX_PACKET_QUEUES || heads == NULL || bytes == NULL) {
        return 0u;
    }
    uint64_t count = 0;
    size_t used = 0;
    os_unfair_lock_lock(&g_ring_lock);
    while (count < cap_heads) {
        BhMacPacketRing *ring = bh_mac_earliest_ring(queue);
        if (ring == nil) {
            break;
        }
        BhMacPacketSlot *slot = [ring front];
        if (slot->head.size > cap_bytes - used) {
            if (count == 0u) {
                bh_common_set_error("packet byte buffer is smaller than the next packet");
            }
            break;
        }
        heads[count] = slot->head;
        heads[count].offset = (uint32_t)used;
        memcpy(bytes + used, slot->data, slot->head.size);
        used += slot->head.size;
        count += 1u;
        [ring pop];
    }
    os_unfair_lock_unlock(&g_ring_lock);
    return count;
}

static bool bh_mac_packets_ready(uint32_t queue_mask) {
    bool ready = false;
    os_unfair_lock_lock(&g_ring_lock);
    for (uint32_t index = 0; index < BH_MAC_MAX_ENCODERS && !ready; ++index) {
        BhMacPacketRing *ring = g_rings[index];
        ready = ring != nil && (queue_mask & (1u << ring->queue)) != 0u && [ring front] != NULL;
    }
    os_unfair_lock_unlock(&g_ring_lock);
    return ready;
}

static bool bh_mac_take_wake(void) {
    return atomic_exchange_explicit(&g_wake_pending, 0u, memory_order_acq_rel) != 0u;
}

static uint32_t bh_mac_wait_for_packets(uint32_t queue_mask, uint64_t deadline_ns) {
    @autoreleasepool {
        if (bh_mac_packets_ready(queue_mask)) {
            return 1u;
        }
        BhMacPacketWaiter *waiter = bh_mac_add_waiter(queue_mask);
        bool ready = bh_mac_packets_ready(queue_mask);
        while (!ready && !bh_mac_take_wake()) {
            uint64_t now = bh_now_ns();
            if (now >= deadline_ns) {
                break;
            }
            bh_mac_wait_semaphore(waiter->arrival, (double)(deadline_ns - now) / 1e9);
            ready = bh_mac_packets_ready(queue_mask);
        }
        bh_mac_remove_waiter(waiter);
        return ready ? 1u : 0u;
    }
}

uint32_t bh_packets_wait(uint32_t queue, uint64_t deadline_ns) {
    return queue < BH_MAC_MAX_PACKET_QUEUES ? bh_mac_wait_for_packets(1u << queue, deadline_ns) : 0u;
}

uint32_t bh_packets_wait_any(uint32_t queue_mask, uint64_t deadline_ns) {
    return bh_mac_wait_for_packets(queue_mask, deadline_ns);
}

void bh_packets_wake(void) {
    atomic_store_explicit(&g_wake_pending, 1u, memory_order_release);
    bh_mac_signal_waiters(BH_MAC_EVERY_WAITER);
}

static void bh_mac_finish_session(VTCompressionSessionRef session, BhMacPacketRing *ring) {
    if (session != NULL) {
        VTCompressionSessionCompleteFrames(session, kCMTimeInvalid);
        VTCompressionSessionInvalidate(session);
        CFRelease(session);
    }
    atomic_store_explicit(&ring->closed, 1u, memory_order_release);
}

@implementation BhMacVideoEncoder {
@public
    VTCompressionSessionRef _session;
    BhMacPacketRing *_ring;
    uint64_t _frameNs;
    uint64_t _mostBuffers;
    uint64_t _pendingEncodes;
    uint64_t _lastPtsNs;
    _Atomic uint32_t _keyframeRequested;
    BOOL _closed;
    BOOL _holdsActivity;
}

- (uint64_t)mostBuffers {
    return _mostBuffers;
}

- (CVPixelBufferRef)beginGpuEncode {
    CVPixelBufferRef buffer = NULL;
    @synchronized(self) {
        if (_closed || _session == NULL || _pendingEncodes >= _mostBuffers) {
            return NULL;
        }
        CVPixelBufferPoolRef pool = VTCompressionSessionGetPixelBufferPool(_session);
        if (pool == NULL) {
            return NULL;
        }
        NSDictionary *limit = @{(__bridge NSString *)kCVPixelBufferPoolAllocationThresholdKey: @(_mostBuffers)};
        if (CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(kCFAllocatorDefault, pool, (__bridge CFDictionaryRef)limit,
                                                                &buffer) != kCVReturnSuccess) {
            return NULL;
        }
        _pendingEncodes += 1u;
        dispatch_group_enter(gpuWork);
    }
    return buffer;
}

- (CVPixelBufferRef)beginSharedEncodeFromPool:(CVPixelBufferPoolRef)pool limit:(uint64_t)limit {
    CVPixelBufferRef buffer = NULL;
    @synchronized(self) {
        if (_closed || _session == NULL || pool == NULL || _pendingEncodes >= _mostBuffers) {
            return NULL;
        }
        NSDictionary *options = @{(__bridge NSString *)kCVPixelBufferPoolAllocationThresholdKey: @(limit)};
        if (CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(kCFAllocatorDefault, pool, (__bridge CFDictionaryRef)options,
                                                                &buffer) != kCVReturnSuccess) {
            return NULL;
        }
        _pendingEncodes += 1u;
        dispatch_group_enter(gpuWork);
    }
    return buffer;
}

- (void)releaseSpareBuffers {
    @synchronized(self) {
        CVPixelBufferPoolRef pool = _closed || _session == NULL ? NULL : VTCompressionSessionGetPixelBufferPool(_session);
        if (pool != NULL) {
            CVPixelBufferPoolFlush(pool, kCVPixelBufferPoolFlushExcessBuffers);
        }
    }
}

- (CVPixelBufferRef)joinGpuEncode:(CVPixelBufferRef)converted {
    @synchronized(self) {
        if (_closed || _session == NULL || _pendingEncodes >= _mostBuffers) {
            return NULL;
        }
        _pendingEncodes += 1u;
        dispatch_group_enter(gpuWork);
        return CVPixelBufferRetain(converted);
    }
}

- (void)leaveGpuEncode {
    @synchronized(self) {
        if (_pendingEncodes > 0u) {
            _pendingEncodes -= 1u;
        }
    }
    dispatch_group_leave(gpuWork);
}

- (BhMacConvertedFrame *)copyLastConverted {
    @synchronized(self) {
        return _closed ? nil : lastConverted;
    }
}

- (void)setLastConverted:(BhMacConvertedFrame *)converted {
    @synchronized(self) {
        if (!_closed) {
            lastConverted = converted;
        }
    }
}

- (void)encodePixelBuffer:(CVPixelBufferRef)buffer ptsNs:(uint64_t)ptsNs keyframe:(BOOL)keyframe {
    VTCompressionSessionRef session = [self copySession];
    if (session == NULL) {
        return;
    }
    if (ptsNs <= _lastPtsNs && _lastPtsNs != 0u) {
        ptsNs = _lastPtsNs + _frameNs;
    }
    _lastPtsNs = ptsNs;
    BOOL force = keyframe || atomic_exchange_explicit(&_keyframeRequested, 0u, memory_order_acq_rel) != 0u;
    NSDictionary *options = force ? @{(__bridge NSString *)kVTEncodeFrameOptionKey_ForceKeyFrame: @YES} : nil;
    OSStatus status = VTCompressionSessionEncodeFrame(
        session, buffer, CMTimeMake((int64_t)ptsNs, (int32_t)BH_MAC_NS_PER_SECOND),
        CMTimeMake((int64_t)_frameNs, (int32_t)BH_MAC_NS_PER_SECOND), (__bridge CFDictionaryRef)options, NULL, NULL);
    CFRelease(session);
    if (status != noErr) {
        bh_mac_push_event(BH_EV_ENCODER_ERROR, (uint32_t)status, handle, 0u, 0u);
    }
}

- (VTCompressionSessionRef)copySession CF_RETURNS_RETAINED {
    @synchronized(self) {
        return _session == NULL ? NULL : (VTCompressionSessionRef)CFRetain(_session);
    }
}

- (VTCompressionSessionRef)copyOpenSession CF_RETURNS_RETAINED {
    @synchronized(self) {
        return _closed ? NULL : [self copySession];
    }
}

- (VTCompressionSessionRef)takeSession CF_RETURNS_RETAINED {
    @synchronized(self) {
        VTCompressionSessionRef session = _session;
        _session = NULL;
        return session;
    }
}

- (void)close {
    @synchronized(self) {
        if (_closed) {
            return;
        }
        _closed = YES;
        lastConverted = nil;
    }
    BhMacPacketRing *ring = _ring;
    dispatch_group_t pending = gpuWork;
    dispatch_time_t limit = dispatch_time(DISPATCH_TIME_NOW, BH_MAC_CLOSE_GPU_WAIT_SECONDS * NSEC_PER_SEC);
    bool drained = dispatch_group_wait(pending, limit) == 0;
    VTCompressionSessionRef session = [self takeSession];
    BOOL holdsActivity = _holdsActivity;
    _holdsActivity = NO;
    dispatch_block_t finish = ^{
        bh_mac_finish_session(session, ring);
        if (holdsActivity) {
            bh_mac_activity_release();
        }
    };
    if (drained) {
        finish();
    } else {
        dispatch_group_notify(pending, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), finish);
    }
}

- (void)dealloc {
    [self close];
}
@end

static int64_t bh_mac_time_ns(CMTime time) {
    return CMTimeConvertScale(time, (int32_t)BH_MAC_NS_PER_SECOND, kCMTimeRoundingMethod_RoundHalfAwayFromZero).value;
}

static int bh_mac_append_parameter_sets(CMFormatDescriptionRef format, uint32_t codec, NSMutableData *out) {
    static const uint8_t start_code[4] = {0, 0, 0, 1};
    size_t count = 0;
    int length_size = 4;
    for (size_t index = 0; index == 0 || index < count; ++index) {
        const uint8_t *set = NULL;
        size_t size = 0;
        OSStatus status = codec == BH_CODEC_HEVC
            ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, index, &set, &size, &count, &length_size)
            : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, index, &set, &size, &count, &length_size);
        if (status != noErr) {
            break;
        }
        if (out != nil) {
            [out appendBytes:start_code length:sizeof(start_code)];
            [out appendBytes:set length:size];
        }
    }
    return length_size;
}

static void bh_mac_append_annex_b(CMBlockBufferRef block, int length_size, NSMutableData *out) {
    static const uint8_t start_code[4] = {0, 0, 0, 1};
    size_t total = CMBlockBufferGetDataLength(block);
    NSMutableData *avcc = [NSMutableData dataWithLength:total];
    if (CMBlockBufferCopyDataBytes(block, 0, total, avcc.mutableBytes) != noErr) {
        return;
    }
    const uint8_t *bytes = avcc.bytes;
    size_t offset = 0;
    while (offset + (size_t)length_size <= total) {
        size_t nal_size = 0;
        for (int index = 0; index < length_size; ++index) {
            nal_size = (nal_size << 8) | bytes[offset + (size_t)index];
        }
        offset += (size_t)length_size;
        if (nal_size > total - offset) {
            break;
        }
        [out appendBytes:start_code length:sizeof(start_code)];
        [out appendBytes:bytes + offset length:nal_size];
        offset += nal_size;
    }
}

static void bh_mac_append_raw(CMBlockBufferRef block, NSMutableData *out) {
    size_t total = block != NULL ? CMBlockBufferGetDataLength(block) : 0u;
    if (total == 0u || total > UINT32_MAX) {
        return;
    }
    [out setLength:total];
    if (CMBlockBufferCopyDataBytes(block, 0, total, out.mutableBytes) != noErr) {
        [out setLength:0];
    }
}

static void bh_mac_video_output(void *context, void *frame_context, OSStatus status, VTEncodeInfoFlags flags, CMSampleBufferRef sample) {
    (void)frame_context;
    @autoreleasepool {
        BhMacPacketRing *ring = (__bridge BhMacPacketRing *)context;
        if (status != noErr || sample == NULL || (flags & kVTEncodeInfo_FrameDropped) != 0) {
            bh_mac_push_event(BH_EV_ENCODER_ERROR, (uint32_t)status, ring->encoder, flags, 0u);
            return;
        }
        NSArray *attachments = (__bridge NSArray *)CMSampleBufferGetSampleAttachmentsArray(sample, false);
        BOOL keyframe = ![attachments.firstObject[(__bridge NSString *)kCMSampleAttachmentKey_NotSync] boolValue];
        NSMutableData *stream = [NSMutableData data];
        if (ring->codec == BH_MAC_CODEC_PRORES) {
            keyframe = YES;
            bh_mac_append_raw(CMSampleBufferGetDataBuffer(sample), stream);
        } else {
            int length_size = bh_mac_append_parameter_sets(CMSampleBufferGetFormatDescription(sample), ring->codec,
                                                           keyframe ? stream : nil);
            bh_mac_append_annex_b(CMSampleBufferGetDataBuffer(sample), length_size, stream);
        }
        CMTime pts = CMSampleBufferGetPresentationTimeStamp(sample);
        CMTime dts = CMSampleBufferGetDecodeTimeStamp(sample);
        uint8_t *copy = stream.length > 0u ? malloc(stream.length) : NULL;
        if (copy == NULL) {
            return;
        }
        memcpy(copy, stream.bytes, stream.length);
        BhPacket packet = {
            .encoder = ring->encoder,
            .pts_ns = bh_mac_time_ns(pts),
            .dts_ns = bh_mac_time_ns(CMTIME_IS_VALID(dts) ? dts : pts),
            .size = (uint32_t)stream.length,
            .flags = keyframe ? BH_MAC_PACKET_KEYFRAME : 0u,
            .track = 0u
        };
        [ring pushPacket:packet data:copy];
    }
}

static OSStatus bh_mac_set_number(VTCompressionSessionRef session, CFStringRef key, int64_t value) {
    return VTSessionSetProperty(session, key, (__bridge CFNumberRef)@(value));
}

static OSStatus bh_mac_set_bitrate(VTCompressionSessionRef session, uint64_t kbps) {
    return bh_mac_set_number(session, kVTCompressionPropertyKey_AverageBitRate,
                             (int64_t)MIN(kbps, BH_MAC_MAX_BITRATE_KBPS) * 1000);
}

static void bh_mac_configure_video(VTCompressionSessionRef session, const BhVideoEncDesc *desc) {
    VTSessionSetProperty(session, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
    VTSessionSetProperty(session, kVTCompressionPropertyKey_ColorPrimaries, kCMFormatDescriptionColorPrimaries_ITU_R_709_2);
    VTSessionSetProperty(session, kVTCompressionPropertyKey_TransferFunction, kCMFormatDescriptionTransferFunction_ITU_R_709_2);
    VTSessionSetProperty(session, kVTCompressionPropertyKey_YCbCrMatrix, kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2);
    bh_mac_set_number(session, kVTCompressionPropertyKey_ExpectedFrameRate, (int64_t)desc->fps_num / desc->fps_den);
    if (desc->codec == BH_MAC_CODEC_PRORES) {
        return;
    }
    VTSessionSetProperty(session, kVTCompressionPropertyKey_AllowFrameReordering,
                         desc->bframes > 0u ? kCFBooleanTrue : kCFBooleanFalse);
    VTSessionSetProperty(session, kVTCompressionPropertyKey_ProfileLevel,
                         desc->codec == BH_CODEC_HEVC ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_High_AutoLevel);
    if (desc->keyint_frames > 0u) {
        bh_mac_set_number(session, kVTCompressionPropertyKey_MaxKeyFrameInterval, desc->keyint_frames);
    }
    if (desc->bitrate_kbps > 0u) {
        bh_mac_set_bitrate(session, desc->bitrate_kbps);
    }
    if (desc->max_kbps > 0u) {
        NSArray *limits = @[@((int64_t)desc->max_kbps * 1000 / 8), @1.0];
        VTSessionSetProperty(session, kVTCompressionPropertyKey_DataRateLimits, (__bridge CFArrayRef)limits);
    }
}

static VTCompressionSessionRef bh_mac_create_session(
    const BhVideoEncDesc *desc,
    BhMacVideoEncoder *encoder,
    CMVideoCodecType codec,
    bool low_latency
) {
    NSMutableDictionary *specification = [NSMutableDictionary dictionary];
    specification[(__bridge NSString *)kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder] = @YES;
    if (low_latency) {
        specification[(__bridge NSString *)kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = @YES;
    }
    NSDictionary *image = @{
        (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey:
            @(encoder->fullRange ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                                 : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
        (__bridge NSString *)kCVPixelBufferWidthKey: @(desc->w),
        (__bridge NSString *)kCVPixelBufferHeightKey: @(desc->h),
        (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (__bridge NSString *)kCVPixelBufferMetalCompatibilityKey: @YES
    };
    VTCompressionSessionRef session = NULL;
    OSStatus status = VTCompressionSessionCreate(
        kCFAllocatorDefault, (int32_t)desc->w, (int32_t)desc->h, codec,
        (__bridge CFDictionaryRef)specification, (__bridge CFDictionaryRef)image, NULL, bh_mac_video_output,
        (__bridge void *)encoder->_ring, &session);
    return status == noErr ? session : NULL;
}

static VTCompressionSessionRef bh_mac_open_session(const BhVideoEncDesc *desc, BhMacVideoEncoder *encoder) {
    VTCompressionSessionRef session = NULL;
    if (desc->codec == BH_MAC_CODEC_PRORES) {
        encoder->lowLatency = NO;
        return bh_mac_create_session(desc, encoder, kCMVideoCodecType_AppleProRes422, false);
    }
    CMVideoCodecType codec = desc->codec == BH_CODEC_HEVC ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264;
    if (desc->bframes == 0u && (desc->flags & BH_VENC_NO_LOW_LATENCY) == 0u) {
        session = bh_mac_create_session(desc, encoder, codec, true);
        if (session != NULL) {
            encoder->lowLatency = YES;
            return session;
        }
    }
    encoder->lowLatency = NO;
    return bh_mac_create_session(desc, encoder, codec, false);
}

static uint64_t bh_mac_most_encode_buffers(const BhVideoEncDesc *desc) {
    uint64_t frames = (uint64_t)desc->fps_num / desc->fps_den / BH_MAC_ENCODE_BACKLOGS_PER_SECOND;
    uint64_t frame_bytes = (uint64_t)desc->w * desc->h * 3u / 2u;
    return MAX(MIN(frames, BH_MAC_LARGEST_ENCODE_BACKLOG_BYTES / frame_bytes), BH_MAC_FEWEST_ENCODE_BUFFERS);
}

uint64_t bh_venc_open(const BhVideoEncDesc *desc) {
    @autoreleasepool {
        if (desc == NULL || desc->w == 0u || desc->h == 0u || (desc->w & 1u) != 0u || (desc->h & 1u) != 0u
            || desc->fps_num == 0u || desc->fps_den == 0u
            || (desc->codec != BH_CODEC_H264 && desc->codec != BH_CODEC_HEVC && desc->codec != BH_MAC_CODEC_PRORES)
            || (desc->backend != BH_BACKEND_AUTO && desc->backend != BH_BACKEND_VIDEOTOOLBOX)) {
            bh_common_set_error("video encoder needs H.264, HEVC or ProRes, VideoToolbox, even size and a frame rate");
            return 0u;
        }
        BhMacPacketRing *ring = bh_mac_ring_open(desc->queue);
        if (ring == nil) {
            return 0u;
        }
        BhMacVideoEncoder *encoder = [[BhMacVideoEncoder alloc] init];
        encoder->width = desc->w;
        encoder->height = desc->h;
        encoder->fullRange = desc->color == 1u;
        encoder->planesBySurface = [NSMutableDictionary dictionary];
        encoder->gpuWork = dispatch_group_create();
        encoder->encodeQueue = dispatch_queue_create(
            "bloody.encode", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
        encoder->_ring = ring;
        ring->codec = desc->codec;
        encoder->_frameNs = (uint64_t)desc->fps_den * BH_MAC_NS_PER_SECOND / desc->fps_num;
        encoder->_mostBuffers = bh_mac_most_encode_buffers(desc);
        encoder->_session = bh_mac_open_session(desc, encoder);
        if (encoder->_session == NULL) {
            bh_common_set_error("VideoToolbox refused a hardware compression session");
            return 0u;
        }
        bh_mac_configure_video(encoder->_session, desc);
        VTCompressionSessionPrepareToEncodeFrames(encoder->_session);
        bh_mac_activity_retain();
        encoder->_holdsActivity = YES;
        uint64_t registered = bh_mac_register(encoder);
        encoder->handle = registered;
        ring->encoder = registered;
        return registered;
    }
}

uint64_t bh_mac_encoders_codec_mask(void) {
    static uint64_t mask;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        CFArrayRef list = NULL;
        if (VTCopyVideoEncoderList(NULL, &list) != noErr || list == NULL) {
            return;
        }
        for (NSDictionary *entry in (__bridge_transfer NSArray *)list) {
            if (![entry[(__bridge NSString *)kVTVideoEncoderList_IsHardwareAccelerated] boolValue]) {
                continue;
            }
            FourCharCode codec = [entry[(__bridge NSString *)kVTVideoEncoderList_CodecType] unsignedIntValue];
            mask |= codec == kCMVideoCodecType_H264 ? 1ull << BH_CODEC_H264 : 0u;
            mask |= codec == kCMVideoCodecType_HEVC ? 1ull << BH_CODEC_HEVC : 0u;
            mask |= codec == kCMVideoCodecType_AppleProRes422 ? 1ull << BH_MAC_CODEC_PRORES : 0u;
        }
    });
    return mask;
}

uint64_t bh_venc_target(uint64_t encoder) {
    @autoreleasepool {
        return bh_mac_lookup(encoder, BhMacVideoEncoder.class) != nil ? encoder : 0u;
    }
}

static uint32_t bh_mac_control_session(BhMacVideoEncoder *video, VTCompressionSessionRef session, uint32_t op, uint64_t value) {
    switch (op) {
        case BH_MAC_VENC_FORCE_KEYFRAME:
            atomic_store_explicit(&video->_keyframeRequested, 1u, memory_order_release);
            return 1u;
        case BH_MAC_VENC_BITRATE_KBPS:
            return bh_mac_set_bitrate(session, value) == noErr ? 1u : 0u;
        case BH_MAC_VENC_FLUSH:
            if (dispatch_group_wait(video->gpuWork, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) != 0) {
                return 0u;
            }
            return VTCompressionSessionCompleteFrames(session, kCMTimeInvalid) == noErr ? 1u : 0u;
        default:
            bh_common_set_error("unknown video encoder control");
            return 0u;
    }
}

uint32_t bh_venc_control(uint64_t encoder, uint32_t op, uint64_t value) {
    @autoreleasepool {
        BhMacVideoEncoder *video = bh_mac_lookup(encoder, BhMacVideoEncoder.class);
        VTCompressionSessionRef session = [video copyOpenSession];
        if (session == NULL) {
            return 0u;
        }
        uint32_t accepted = bh_mac_control_session(video, session, op, value);
        CFRelease(session);
        return accepted;
    }
}

@interface BhMacAudioEncoder : NSObject {
@public
    uint64_t handle;
    uint32_t rate;
    uint32_t channels;
    uint32_t track;
    AudioConverterRef converter;
    BhMacPacketRing *ring;
    NSMutableData *fifo;
    NSMutableData *staged;
    NSMutableData *output;
    uint64_t basePtsNs;
    uint64_t packetCount;
    BOOL started;
}
- (void)close;
@end

@implementation BhMacAudioEncoder
- (void)close {
    @synchronized(self) {
        if (converter != NULL) {
            AudioConverterDispose(converter);
            converter = NULL;
            atomic_store_explicit(&ring->closed, 1u, memory_order_release);
        }
    }
}

- (void)dealloc {
    [self close];
}
@end

static OSStatus bh_mac_aac_input(
    AudioConverterRef converter,
    UInt32 *packet_count,
    AudioBufferList *buffers,
    AudioStreamPacketDescription **descriptions,
    void *context
) {
    (void)converter;
    (void)descriptions;
    BhMacAudioEncoder *encoder = (__bridge BhMacAudioEncoder *)context;
    size_t frame_bytes = sizeof(float) * encoder->channels;
    UInt32 frames = (UInt32)MIN((size_t)*packet_count, encoder->fifo.length / frame_bytes);
    *packet_count = frames;
    if (frames == 0u) {
        return BH_MAC_AAC_NEEDS_INPUT;
    }
    [encoder->staged setLength:0];
    [encoder->staged appendBytes:encoder->fifo.bytes length:frames * frame_bytes];
    [encoder->fifo replaceBytesInRange:NSMakeRange(0, frames * frame_bytes) withBytes:NULL length:0];
    buffers->mBuffers[0].mData = encoder->staged.mutableBytes;
    buffers->mBuffers[0].mDataByteSize = (UInt32)(frames * frame_bytes);
    buffers->mBuffers[0].mNumberChannels = encoder->channels;
    return noErr;
}

static bool bh_mac_emit_aac(BhMacAudioEncoder *encoder, const uint8_t *data, size_t size, int64_t pts_ns, uint32_t flags) {
    uint8_t *copy = malloc(size);
    if (copy == NULL) {
        return false;
    }
    memcpy(copy, data, size);
    BhPacket packet = {
        .encoder = encoder->handle,
        .pts_ns = pts_ns,
        .dts_ns = pts_ns,
        .size = (uint32_t)size,
        .flags = flags,
        .track = encoder->track
    };
    [encoder->ring pushPacket:packet data:copy];
    return true;
}

static bool bh_mac_audio_specific_config(uint32_t rate, uint32_t channels, uint8_t config[2]) {
    static const uint32_t rates[] = {96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000};
    for (uint32_t index = 0; index < sizeof(rates) / sizeof(rates[0]); ++index) {
        if (rates[index] == rate) {
            uint32_t bits = (2u << 11) | (index << 7) | (channels << 3);
            config[0] = (uint8_t)(bits >> 8);
            config[1] = (uint8_t)(bits & 0xffu);
            return true;
        }
    }
    return false;
}

uint64_t bh_aenc_open(const BhAudioEncDesc *desc) {
    @autoreleasepool {
        uint8_t config[2];
        if (desc == NULL || desc->codec != BH_CODEC_AAC || desc->channels == 0u || desc->channels > 2u
            || !bh_mac_audio_specific_config(desc->rate, desc->channels, config)) {
            bh_common_set_error("audio encoder supports AAC-LC, 1 or 2 channels, standard sample rates");
            return 0u;
        }
        AudioStreamBasicDescription input = {
            .mSampleRate = desc->rate,
            .mFormatID = kAudioFormatLinearPCM,
            .mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            .mBytesPerPacket = (UInt32)sizeof(float) * desc->channels,
            .mFramesPerPacket = 1,
            .mBytesPerFrame = (UInt32)sizeof(float) * desc->channels,
            .mChannelsPerFrame = desc->channels,
            .mBitsPerChannel = 32
        };
        AudioStreamBasicDescription output = {
            .mSampleRate = desc->rate,
            .mFormatID = kAudioFormatMPEG4AAC,
            .mFramesPerPacket = BH_MAC_AAC_FRAMES,
            .mChannelsPerFrame = desc->channels
        };
        AudioConverterRef converter = NULL;
        if (AudioConverterNew(&input, &output, &converter) != noErr) {
            bh_common_set_error("AudioToolbox cannot create an AAC encoder");
            return 0u;
        }
        UInt32 bitrate = desc->bitrate_kbps * 1000u;
        if (bitrate != 0u
            && AudioConverterSetProperty(converter, kAudioConverterEncodeBitRate, sizeof(bitrate), &bitrate) != noErr) {
            AudioConverterDispose(converter);
            bh_common_set_error("AAC bitrate is not supported for this format");
            return 0u;
        }
        UInt32 max_packet = 0;
        UInt32 property_size = sizeof(max_packet);
        AudioConverterGetProperty(converter, kAudioConverterPropertyMaximumOutputPacketSize, &property_size, &max_packet);
        BhMacPacketRing *ring = bh_mac_ring_open(desc->queue);
        if (ring == nil) {
            AudioConverterDispose(converter);
            return 0u;
        }
        BhMacAudioEncoder *encoder = [[BhMacAudioEncoder alloc] init];
        encoder->rate = desc->rate;
        encoder->channels = desc->channels;
        encoder->track = desc->track;
        encoder->converter = converter;
        encoder->ring = ring;
        encoder->fifo = [NSMutableData data];
        encoder->staged = [NSMutableData data];
        encoder->output = [NSMutableData dataWithLength:MAX(max_packet, 8192u)];
        encoder->handle = bh_mac_register(encoder);
        return encoder->handle;
    }
}

static uint32_t bh_mac_encode_aac(BhMacAudioEncoder *audio, const float *pcm, size_t samples, uint64_t pts_ns) {
    @synchronized(audio) {
        if (audio->converter == NULL) {
            return 0u;
        }
        if (!audio->started) {
            audio->started = YES;
            audio->basePtsNs = pts_ns;
            uint8_t config[2];
            bh_mac_audio_specific_config(audio->rate, audio->channels, config);
            bh_mac_emit_aac(audio, config, sizeof(config), (int64_t)pts_ns, BH_MAC_PACKET_CONFIG);
        }
        [audio->fifo appendBytes:pcm length:samples * sizeof(float)];
        size_t block_bytes = sizeof(float) * audio->channels * BH_MAC_AAC_FRAMES;
        while (audio->fifo.length >= block_bytes) {
            AudioBufferList list = {
                .mNumberBuffers = 1,
                .mBuffers = {{
                    .mNumberChannels = audio->channels,
                    .mDataByteSize = (UInt32)audio->output.length,
                    .mData = audio->output.mutableBytes
                }}
            };
            UInt32 produced = 1;
            AudioStreamPacketDescription description = {0};
            OSStatus status = AudioConverterFillComplexBuffer(audio->converter, bh_mac_aac_input, (__bridge void *)audio,
                                                              &produced, &list, &description);
            if (status != noErr && status != BH_MAC_AAC_NEEDS_INPUT) {
                bh_mac_push_event(BH_EV_ENCODER_ERROR, (uint32_t)status, audio->handle, 0u, 0u);
                return 0u;
            }
            if (produced == 0u) {
                break;
            }
            int64_t packet_pts = (int64_t)(audio->basePtsNs
                + audio->packetCount * BH_MAC_AAC_FRAMES * BH_MAC_NS_PER_SECOND / audio->rate);
            audio->packetCount += 1u;
            bh_mac_emit_aac(audio, audio->output.bytes, list.mBuffers[0].mDataByteSize, packet_pts, BH_MAC_PACKET_KEYFRAME);
        }
        return 1u;
    }
}

uint32_t bh_aenc_push(uint64_t encoder, const float *pcm, size_t samples, uint64_t pts_ns) {
    @autoreleasepool {
        BhMacAudioEncoder *audio = bh_mac_lookup(encoder, BhMacAudioEncoder.class);
        if (audio == nil || pcm == NULL || samples % audio->channels != 0u) {
            return 0u;
        }
        return bh_mac_encode_aac(audio, pcm, samples, pts_ns);
    }
}

void bh_enc_close(uint64_t encoder) {
    @autoreleasepool {
        [(BhMacVideoEncoder *)bh_mac_claim(encoder, BhMacVideoEncoder.class) close];
        [(BhMacAudioEncoder *)bh_mac_claim(encoder, BhMacAudioEncoder.class) close];
        bh_mac_shared_pools_prune();
    }
}

void bh_mac_encoders_close_all(void) {
    for (BhMacVideoEncoder *video in bh_mac_objects(BhMacVideoEncoder.class)) {
        bh_enc_close(video->handle);
    }
    for (BhMacAudioEncoder *audio in bh_mac_objects(BhMacAudioEncoder.class)) {
        bh_enc_close(audio->handle);
    }
    os_unfair_lock_lock(&g_ring_lock);
    for (uint32_t index = 0; index < BH_MAC_MAX_ENCODERS; ++index) {
        g_rings[index] = nil;
    }
    os_unfair_lock_unlock(&g_ring_lock);
}
