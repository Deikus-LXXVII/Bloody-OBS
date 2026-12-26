#include <initguid.h>
#include <mfapi.h>
#include <mfidl.h>
#include <mferror.h>
#include <mftransform.h>
#include <strmif.h>
#include <codecapi.h>
#include <wmcodecdsp.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include "win_internal.h"

#define BH_QUEUE_COUNT 8u
#define BH_QUEUE_PACKETS 1024u
#define BH_QUEUE_VIDEO_BYTES (8u * 1024u * 1024u)
#define BH_QUEUE_AUDIO_BYTES (256u * 1024u)
#define BH_QUEUE_AUDIO_INDEX 1u
#define BH_QUEUE_WAIT_LIMIT_MS 1000u
#define BH_PENDING_FRAMES 4u
#define BH_SURFACES_INITIAL 4u
#define BH_SURFACES_MAX 16u
#define BH_DRAIN_TIMEOUT_MS 2000u
#define BH_VENDOR_NVIDIA 0x10deu
#define BH_VENDOR_AMD 0x1002u
#define BH_VENDOR_INTEL 0x8086u
#define BH_AV1_OBU_SEQUENCE_HEADER 1u
#define BH_AV1_OBU_TEMPORAL_DELIMITER 2u
#define BH_AV1_CONFIG_RECORD_MARKER 0x81u
#define BH_AV1_CONFIG_RECORD_BYTES 4u

typedef struct BhPacketQueue {
    BhPacket heads[BH_QUEUE_PACKETS];
    uint8_t *bytes;
    size_t byte_cap;
    uint32_t encoders;
    _Atomic uint64_t head;
    _Atomic uint64_t tail;
    _Atomic uint64_t byte_head;
    uint64_t byte_tail;
    SRWLOCK producers;
    HANDLE ready;
} BhPacketQueue;

typedef struct BhPendingFrame {
    IMFSample *sample;
    bool keyframe;
} BhPendingFrame;

struct BhVideoEncoder {
    IMFAsyncCallback callback;
    _Atomic long references;
    CRITICAL_SECTION lock;
    IMFActivate *activate;
    IMFTransform *transform;
    IMFMediaEventGenerator *events;
    ICodecAPI *codec_api;
    IMFVideoSampleAllocatorEx *allocator;
    MFT_OUTPUT_STREAM_INFO output_info;
    DWORD input_stream;
    DWORD output_stream;
    BhPendingFrame pending[BH_PENDING_FRAMES];
    uint32_t pending_first;
    uint32_t pending_count;
    uint32_t need_input;
    bool closing;
    bool draining;
    bool keyframe_requested;
    HANDLE drained;
    uint32_t codec;
    uint32_t queue;
    uint32_t width;
    uint32_t height;
    uint32_t fps_num;
    uint32_t fps_den;
    LONGLONG last_time;
    uint64_t handle;
    uint64_t target;
};

typedef struct BhAudioEncoder {
    IMFTransform *transform;
    MFT_OUTPUT_STREAM_INFO output_info;
    uint32_t rate;
    uint32_t channels;
    uint32_t track;
    uint32_t queue;
    uint64_t handle;
} BhAudioEncoder;

typedef struct BhEncoderCaps {
    uint32_t generation;
    uint64_t backends;
    uint64_t codecs;
} BhEncoderCaps;

static BhPacketQueue g_queues[BH_QUEUE_COUNT];
static INIT_ONCE g_queues_once = INIT_ONCE_STATIC_INIT;
static SRWLOCK g_platform_lock = SRWLOCK_INIT;
static bool g_media_foundation_started;
static IMFDXGIDeviceManager *g_device_manager;
static ID3D11Device *g_managed_device;
static HANDLE g_packets_wake;
static _Atomic bool g_packets_wake_pending;
static _Atomic uint32_t g_open_encoders;
static BhEncoderCaps g_encoder_caps;
static SRWLOCK g_encoder_caps_lock = SRWLOCK_INIT;
static _Atomic uint32_t g_encoder_caps_generation = 1u;

static void bh_queues_close_events(void) {
    for (uint32_t i = 0; i < BH_QUEUE_COUNT; ++i) {
        if (g_queues[i].ready != NULL) {
            CloseHandle(g_queues[i].ready);
            g_queues[i].ready = NULL;
        }
    }
    if (g_packets_wake != NULL) {
        CloseHandle(g_packets_wake);
        g_packets_wake = NULL;
    }
}

static BOOL CALLBACK bh_queues_init(PINIT_ONCE once, PVOID parameter, PVOID *context) {
    (void)once;
    (void)parameter;
    (void)context;
    g_packets_wake = CreateEventW(NULL, FALSE, FALSE, NULL);
    bool created = g_packets_wake != NULL;
    for (uint32_t i = 0; i < BH_QUEUE_COUNT && created; ++i) {
        InitializeSRWLock(&g_queues[i].producers);
        g_queues[i].ready = CreateEventW(NULL, FALSE, FALSE, NULL);
        created = g_queues[i].ready != NULL;
        g_queues[i].byte_cap = i == BH_QUEUE_AUDIO_INDEX ? BH_QUEUE_AUDIO_BYTES : BH_QUEUE_VIDEO_BYTES;
    }
    if (!created) {
        bh_win_fail("packet queue events", HRESULT_FROM_WIN32(GetLastError()));
        bh_queues_close_events();
    }
    return created ? TRUE : FALSE;
}

static BhPacketQueue *bh_queue(uint32_t index) {
    if (index >= BH_QUEUE_COUNT) {
        bh_common_set_error("packet queue index is out of range");
        return NULL;
    }
    return InitOnceExecuteOnce(&g_queues_once, bh_queues_init, NULL, NULL) ? &g_queues[index] : NULL;
}

static bool bh_queue_empty(const BhPacketQueue *queue) {
    return atomic_load_explicit(&queue->tail, memory_order_acquire) == atomic_load_explicit(&queue->head, memory_order_acquire);
}

static void bh_queue_reclaim(BhPacketQueue *queue) {
    AcquireSRWLockExclusive(&queue->producers);
    if (queue->encoders == 0u && bh_queue_empty(queue)) {
        free(queue->bytes);
        queue->bytes = NULL;
    }
    ReleaseSRWLockExclusive(&queue->producers);
}

static bool bh_encoder_admit(uint32_t queue_index) {
    BhPacketQueue *queue = bh_queue(queue_index);
    if (queue == NULL) {
        return false;
    }
    AcquireSRWLockExclusive(&queue->producers);
    if (queue->bytes == NULL) {
        queue->bytes = (uint8_t *)malloc(queue->byte_cap);
    }
    bool ready = queue->bytes != NULL;
    queue->encoders += ready ? 1u : 0u;
    ReleaseSRWLockExclusive(&queue->producers);
    if (ready) {
        atomic_fetch_add_explicit(&g_open_encoders, 1u, memory_order_acq_rel);
    } else {
        bh_common_set_error("packet queue allocation failed");
    }
    return ready;
}

static void bh_encoder_retire(uint32_t queue_index) {
    BhPacketQueue *queue = bh_queue(queue_index);
    AcquireSRWLockExclusive(&queue->producers);
    queue->encoders -= 1u;
    ReleaseSRWLockExclusive(&queue->producers);
    bh_queue_reclaim(queue);
    if (atomic_fetch_sub_explicit(&g_open_encoders, 1u, memory_order_acq_rel) == 1u) {
        bh_gfx_trim();
    }
}

bool bh_encoders_open(void) {
    return atomic_load_explicit(&g_open_encoders, memory_order_acquire) != 0u;
}

static void bh_queue_copy_in(BhPacketQueue *queue, uint64_t position, const uint8_t *source, size_t size) {
    if (size == 0u || source == NULL) {
        return;
    }
    size_t at = (size_t)(position % queue->byte_cap);
    size_t first = size < queue->byte_cap - at ? size : queue->byte_cap - at;
    memcpy(queue->bytes + at, source, first);
    if (size > first) {
        memcpy(queue->bytes, source + first, size - first);
    }
}

static void bh_queue_copy_out(const BhPacketQueue *queue, size_t at, uint8_t *destination, size_t size) {
    if (size == 0u || destination == NULL) {
        return;
    }
    size_t first = size < queue->byte_cap - at ? size : queue->byte_cap - at;
    memcpy(destination, queue->bytes + at, first);
    if (size > first) {
        memcpy(destination + first, queue->bytes, size - first);
    }
}

static bool bh_queue_push(uint32_t index, BhPacket packet, const uint8_t *prefix, size_t prefix_size, const uint8_t *data,
                          size_t data_size) {
    BhPacketQueue *queue = bh_queue(index);
    if (queue == NULL) {
        return false;
    }
    size_t total = prefix_size + data_size;
    bool pushed = false;
    AcquireSRWLockExclusive(&queue->producers);
    uint64_t tail = atomic_load_explicit(&queue->tail, memory_order_relaxed);
    uint64_t head = atomic_load_explicit(&queue->head, memory_order_acquire);
    uint64_t used = queue->byte_tail - atomic_load_explicit(&queue->byte_head, memory_order_acquire);
    if (queue->bytes != NULL && tail - head < BH_QUEUE_PACKETS && total <= queue->byte_cap - used) {
        bh_queue_copy_in(queue, queue->byte_tail, prefix, prefix_size);
        bh_queue_copy_in(queue, queue->byte_tail + prefix_size, data, data_size);
        packet.offset = (uint32_t)(queue->byte_tail % queue->byte_cap);
        packet.size = (uint32_t)total;
        queue->heads[tail % BH_QUEUE_PACKETS] = packet;
        queue->byte_tail += total;
        atomic_store_explicit(&queue->tail, tail + 1u, memory_order_release);
        pushed = true;
    }
    ReleaseSRWLockExclusive(&queue->producers);
    if (pushed) {
        SetEvent(queue->ready);
    }
    return pushed;
}

uint64_t bh_packets_read(uint32_t queue_index, BhPacket *heads, size_t cap_heads, uint8_t *bytes, size_t cap_bytes) {
    BhPacketQueue *queue = bh_queue(queue_index);
    if (queue == NULL || heads == NULL || bytes == NULL) {
        return 0u;
    }
    uint64_t head = atomic_load_explicit(&queue->head, memory_order_relaxed);
    uint64_t tail = atomic_load_explicit(&queue->tail, memory_order_acquire);
    uint64_t count = 0u;
    size_t written = 0u;
    while (head < tail && count < cap_heads) {
        BhPacket packet = queue->heads[head % BH_QUEUE_PACKETS];
        if (packet.size > cap_bytes - written) {
            if (count == 0u) {
                bh_common_set_error("next packet is larger than the read buffer");
            }
            break;
        }
        bh_queue_copy_out(queue, packet.offset, bytes + written, packet.size);
        packet.offset = (uint32_t)written;
        heads[count] = packet;
        written += packet.size;
        head += 1u;
        count += 1u;
        atomic_fetch_add_explicit(&queue->byte_head, packet.size, memory_order_release);
        atomic_store_explicit(&queue->head, head, memory_order_release);
    }
    if (count != 0u && bh_queue_empty(queue)) {
        bh_queue_reclaim(queue);
    }
    return count;
}

static DWORD bh_packets_wait_ms(uint64_t now_ns, uint64_t deadline_ns) {
    uint64_t milliseconds = (deadline_ns - now_ns) / 1000000ull + 1u;
    return milliseconds > BH_QUEUE_WAIT_LIMIT_MS ? BH_QUEUE_WAIT_LIMIT_MS : (DWORD)milliseconds;
}

uint32_t bh_packets_wait(uint32_t queue_index, uint64_t deadline_ns) {
    BhPacketQueue *queue = bh_queue(queue_index);
    if (queue == NULL) {
        return 0u;
    }
    for (;;) {
        if (!bh_queue_empty(queue)) {
            return 1u;
        }
        uint64_t now = bh_now_ns();
        if (now >= deadline_ns) {
            return 0u;
        }
        WaitForSingleObject(queue->ready, bh_packets_wait_ms(now, deadline_ns));
    }
}

static bool bh_queues_filled(uint32_t queue_mask) {
    for (uint32_t i = 0u; i < BH_QUEUE_COUNT; ++i) {
        if ((queue_mask & (1u << i)) != 0u && !bh_queue_empty(&g_queues[i])) {
            return true;
        }
    }
    return false;
}

uint32_t bh_packets_wait_any(uint32_t queue_mask, uint64_t deadline_ns) {
    if (bh_queue(0u) == NULL) {
        return 0u;
    }
    HANDLE handles[BH_QUEUE_COUNT + 1u];
    DWORD count = 0u;
    for (uint32_t i = 0u; i < BH_QUEUE_COUNT; ++i) {
        if ((queue_mask & (1u << i)) != 0u) {
            handles[count++] = g_queues[i].ready;
        }
    }
    handles[count++] = g_packets_wake;
    for (;;) {
        if (bh_queues_filled(queue_mask)) {
            return 1u;
        }
        if (atomic_exchange_explicit(&g_packets_wake_pending, false, memory_order_acq_rel)) {
            return bh_queues_filled(queue_mask) ? 1u : 0u;
        }
        uint64_t now = bh_now_ns();
        if (now >= deadline_ns ||
            WaitForMultipleObjects(count, handles, FALSE, bh_packets_wait_ms(now, deadline_ns)) == WAIT_FAILED) {
            return bh_queues_filled(queue_mask) ? 1u : 0u;
        }
    }
}

void bh_packets_wake(void) {
    if (bh_queue(0u) == NULL) {
        return;
    }
    atomic_store_explicit(&g_packets_wake_pending, true, memory_order_release);
    SetEvent(g_packets_wake);
}

void bh_packets_reset(void) {
    if (bh_queue(0u) == NULL) {
        return;
    }
    for (uint32_t i = 0; i < BH_QUEUE_COUNT; ++i) {
        BhPacketQueue *queue = &g_queues[i];
        AcquireSRWLockExclusive(&queue->producers);
        free(queue->bytes);
        queue->bytes = NULL;
        queue->byte_tail = 0u;
        atomic_store_explicit(&queue->byte_head, 0u, memory_order_relaxed);
        atomic_store_explicit(&queue->head, 0u, memory_order_relaxed);
        atomic_store_explicit(&queue->tail, 0u, memory_order_release);
        ReleaseSRWLockExclusive(&queue->producers);
    }
    atomic_store_explicit(&g_packets_wake_pending, false, memory_order_release);
    ResetEvent(g_packets_wake);
}

bool bh_media_foundation_start(void) {
    bh_win_prepare();
    AcquireSRWLockExclusive(&g_platform_lock);
    if (!g_media_foundation_started) {
        HRESULT result = MFStartup(MF_VERSION, MFSTARTUP_FULL);
        g_media_foundation_started = SUCCEEDED(result);
        if (FAILED(result)) {
            bh_win_fail("MFStartup", result);
        }
    }
    bool started = g_media_foundation_started;
    ReleaseSRWLockExclusive(&g_platform_lock);
    return started;
}

static bool bh_platform_device_manager(void) {
    AcquireSRWLockExclusive(&g_platform_lock);
    if (g_device_manager != NULL && g_managed_device != bh_gfx_device()) {
        BH_RELEASE(g_device_manager);
    }
    if (g_device_manager == NULL) {
        UINT token = 0;
        HRESULT result = MFCreateDXGIDeviceManager(&token, &g_device_manager);
        if (SUCCEEDED(result)) {
            result = IMFDXGIDeviceManager_ResetDevice(g_device_manager, (IUnknown *)bh_gfx_device(), token);
        }
        if (FAILED(result)) {
            bh_win_fail("DXGI device manager", result);
            BH_RELEASE(g_device_manager);
        }
        g_managed_device = bh_gfx_device();
    }
    bool ready = g_device_manager != NULL;
    ReleaseSRWLockExclusive(&g_platform_lock);
    return ready;
}

static uint32_t bh_activate_vendor(IMFActivate *activate) {
    wchar_t text[16] = {0};
    if (FAILED(IMFActivate_GetString(activate, &MFT_ENUM_HARDWARE_VENDOR_ID_Attribute, text, 16, NULL)) ||
        wcslen(text) < 5) {
        return 0u;
    }
    return (uint32_t)wcstoul(text + 4, NULL, 16);
}

static HRESULT bh_hardware_encoders(const GUID *subtype, IMFActivate ***activates_out, uint32_t *count_out) {
    MFT_REGISTER_TYPE_INFO input = {MFMediaType_Video, MFVideoFormat_NV12};
    MFT_REGISTER_TYPE_INFO output = {MFMediaType_Video, *subtype};
    UINT32 count = 0;
    HRESULT result = MFTEnumEx(MFT_CATEGORY_VIDEO_ENCODER, MFT_ENUM_FLAG_HARDWARE | MFT_ENUM_FLAG_SORTANDFILTER, &input,
                               &output, activates_out, &count);
    *count_out = SUCCEEDED(result) ? count : 0u;
    return result;
}

static void bh_activates_free(IMFActivate **activates, uint32_t count) {
    for (uint32_t i = 0; i < count; ++i) {
        IMFActivate_Release(activates[i]);
    }
    CoTaskMemFree(activates);
}

static uint64_t bh_backend_mask(IMFActivate **activates, uint32_t count) {
    uint64_t mask = count > 0u ? 1ull << BH_BACKEND_MEDIAFOUNDATION : 0u;
    for (uint32_t i = 0; i < count; ++i) {
        uint32_t vendor = bh_activate_vendor(activates[i]);
        if (vendor == BH_VENDOR_NVIDIA) {
            mask |= 1ull << BH_BACKEND_NVENC;
        } else if (vendor == BH_VENDOR_AMD) {
            mask |= 1ull << BH_BACKEND_AMF;
        } else if (vendor == BH_VENDOR_INTEL) {
            mask |= 1ull << BH_BACKEND_QSV;
        }
    }
    return mask;
}

static const GUID *bh_codec_subtype(uint32_t codec) {
    return codec == BH_CODEC_HEVC ? &MFVideoFormat_HEVC : codec == BH_CODEC_AV1 ? &MFVideoFormat_AV1 : &MFVideoFormat_H264;
}

static bool bh_encoder_caps_enumerate(BhEncoderCaps *caps) {
    static const uint32_t codecs[] = {BH_CODEC_H264, BH_CODEC_HEVC, BH_CODEC_AV1};
    bool complete = true;
    for (uint32_t i = 0; i < 3u; ++i) {
        IMFActivate **activates = NULL;
        uint32_t count = 0u;
        complete = SUCCEEDED(bh_hardware_encoders(bh_codec_subtype(codecs[i]), &activates, &count)) && complete;
        caps->codecs |= count > 0u ? 1ull << codecs[i] : 0u;
        if (codecs[i] == BH_CODEC_H264) {
            caps->backends = bh_backend_mask(activates, count);
        }
        bh_activates_free(activates, count);
    }
    return complete;
}

void bh_encoders_caps(uint64_t *backends_out, uint64_t *codecs_out) {
    BhEncoderCaps caps = {0};
    AcquireSRWLockExclusive(&g_encoder_caps_lock);
    uint32_t generation = atomic_load_explicit(&g_encoder_caps_generation, memory_order_acquire);
    if (g_encoder_caps.generation == generation) {
        caps = g_encoder_caps;
    } else if (bh_media_foundation_start() && bh_encoder_caps_enumerate(&caps)) {
        caps.generation = generation;
        g_encoder_caps = caps;
    }
    ReleaseSRWLockExclusive(&g_encoder_caps_lock);
    *backends_out = caps.backends;
    *codecs_out = caps.codecs;
}

void bh_encoders_forget_caps(void) {
    atomic_fetch_add_explicit(&g_encoder_caps_generation, 1u, memory_order_acq_rel);
}

static void bh_codec_set_u32(ICodecAPI *codec, const GUID *property, uint32_t value) {
    VARIANT variant;
    VariantInit(&variant);
    variant.vt = VT_UI4;
    variant.ulVal = value;
    ICodecAPI_SetValue(codec, property, &variant);
}

static void bh_codec_set_flag(ICodecAPI *codec, const GUID *property, bool value) {
    VARIANT variant;
    VariantInit(&variant);
    variant.vt = VT_BOOL;
    variant.boolVal = value ? VARIANT_TRUE : VARIANT_FALSE;
    ICodecAPI_SetValue(codec, property, &variant);
}

static HRESULT bh_video_type(const BhVideoEncDesc *desc, const GUID *subtype, IMFMediaType **type_out) {
    IMFMediaType *type = NULL;
    HRESULT result = MFCreateMediaType(&type);
    if (FAILED(result)) {
        return result;
    }
    IMFMediaType_SetGUID(type, &MF_MT_MAJOR_TYPE, &MFMediaType_Video);
    IMFMediaType_SetGUID(type, &MF_MT_SUBTYPE, subtype);
    IMFMediaType_SetUINT64(type, &MF_MT_FRAME_SIZE, ((UINT64)desc->w << 32) | desc->h);
    IMFMediaType_SetUINT64(type, &MF_MT_FRAME_RATE, ((UINT64)desc->fps_num << 32) | desc->fps_den);
    IMFMediaType_SetUINT64(type, &MF_MT_PIXEL_ASPECT_RATIO, ((UINT64)1 << 32) | 1u);
    IMFMediaType_SetUINT32(type, &MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
    IMFMediaType_SetUINT32(type, &MF_MT_VIDEO_NOMINAL_RANGE, MFNominalRange_16_235);
    IMFMediaType_SetUINT32(type, &MF_MT_YUV_MATRIX, MFVideoTransferMatrix_BT709);
    IMFMediaType_SetUINT32(type, &MF_MT_VIDEO_PRIMARIES, MFVideoPrimaries_BT709);
    IMFMediaType_SetUINT32(type, &MF_MT_TRANSFER_FUNCTION, MFVideoTransFunc_709);
    *type_out = type;
    return S_OK;
}

static HRESULT bh_video_allocator(BhVideoEncoder *encoder, IMFMediaType *input_type) {
    HRESULT result = MFCreateVideoSampleAllocatorEx(&IID_IMFVideoSampleAllocatorEx, (void **)&encoder->allocator);
    if (FAILED(result)) {
        return result;
    }
    result = IMFVideoSampleAllocatorEx_SetDirectXManager(encoder->allocator, (IUnknown *)g_device_manager);
    IMFAttributes *attributes = NULL;
    if (SUCCEEDED(result)) {
        result = MFCreateAttributes(&attributes, 2);
    }
    if (SUCCEEDED(result)) {
        IMFAttributes_SetUINT32(attributes, &MF_SA_D3D11_BINDFLAGS, D3D11_BIND_RENDER_TARGET);
        IMFAttributes_SetUINT32(attributes, &MF_SA_D3D11_USAGE, D3D11_USAGE_DEFAULT);
        result = IMFVideoSampleAllocatorEx_InitializeSampleAllocatorEx(encoder->allocator, BH_SURFACES_INITIAL, BH_SURFACES_MAX,
                                                                       attributes, input_type);
    }
    BH_RELEASE(attributes);
    return result;
}

static void bh_video_release_transform(BhVideoEncoder *encoder) {
    if (encoder->allocator != NULL) {
        IMFVideoSampleAllocatorEx_UninitializeSampleAllocator(encoder->allocator);
    }
    BH_RELEASE(encoder->allocator);
    BH_RELEASE(encoder->events);
    BH_RELEASE(encoder->codec_api);
    BH_RELEASE(encoder->transform);
    if (encoder->activate != NULL) {
        IMFActivate_ShutdownObject(encoder->activate);
    }
    BH_RELEASE(encoder->activate);
}

static HRESULT bh_video_configure(BhVideoEncoder *encoder, IMFActivate *activate, const BhVideoEncDesc *desc,
                                  const GUID *subtype) {
    IMFActivate_AddRef(activate);
    encoder->activate = activate;
    HRESULT result = IMFActivate_ActivateObject(activate, &IID_IMFTransform, (void **)&encoder->transform);
    if (FAILED(result)) {
        return result;
    }
    IMFAttributes *attributes = NULL;
    result = IMFTransform_GetAttributes(encoder->transform, &attributes);
    if (FAILED(result)) {
        return result;
    }
    IMFAttributes_SetUINT32(attributes, &MF_TRANSFORM_ASYNC_UNLOCK, TRUE);
    UINT32 d3d11_aware = 0;
    IMFAttributes_GetUINT32(attributes, &MF_SA_D3D11_AWARE, &d3d11_aware);
    IMFAttributes_Release(attributes);
    if (!d3d11_aware) {
        return MF_E_UNSUPPORTED_D3D_TYPE;
    }
    if (IMFTransform_GetStreamIDs(encoder->transform, 1, &encoder->input_stream, 1, &encoder->output_stream) == E_NOTIMPL) {
        encoder->input_stream = 0;
        encoder->output_stream = 0;
    }
    result = IMFTransform_ProcessMessage(encoder->transform, MFT_MESSAGE_SET_D3D_MANAGER, (ULONG_PTR)g_device_manager);
    if (FAILED(result)) {
        return result;
    }
    result = IMFTransform_QueryInterface(encoder->transform, &IID_ICodecAPI, (void **)&encoder->codec_api);
    if (FAILED(result)) {
        return result;
    }
    uint32_t bitrate = desc->bitrate_kbps * 1000u;
    uint32_t mode = desc->rate_control == 1u ? eAVEncCommonRateControlMode_PeakConstrainedVBR
                    : desc->rate_control == 2u ? eAVEncCommonRateControlMode_Quality
                                               : eAVEncCommonRateControlMode_CBR;
    bh_codec_set_u32(encoder->codec_api, &CODECAPI_AVEncCommonRateControlMode, mode);
    bh_codec_set_u32(encoder->codec_api, &CODECAPI_AVEncCommonMeanBitRate, bitrate);
    if (desc->max_kbps != 0u) {
        bh_codec_set_u32(encoder->codec_api, &CODECAPI_AVEncCommonMaxBitRate, desc->max_kbps * 1000u);
    }
    if (desc->keyint_frames != 0u) {
        bh_codec_set_u32(encoder->codec_api, &CODECAPI_AVEncMPVGOPSize, desc->keyint_frames);
    }
    bh_codec_set_u32(encoder->codec_api, &CODECAPI_AVEncMPVDefaultBPictureCount, desc->bframes);
    bh_codec_set_flag(encoder->codec_api, &CODECAPI_AVLowLatencyMode, desc->bframes == 0u);

    IMFMediaType *output_type = NULL;
    result = bh_video_type(desc, subtype, &output_type);
    if (FAILED(result)) {
        return result;
    }
    IMFMediaType_SetUINT32(output_type, &MF_MT_AVG_BITRATE, bitrate);
    uint32_t profile = desc->profile != 0u ? desc->profile
                       : desc->codec == BH_CODEC_HEVC ? (uint32_t)eAVEncH265VProfile_Main_420_8
                       : desc->codec == BH_CODEC_AV1 ? 0u
                                                     : (uint32_t)eAVEncH264VProfile_High;
    if (profile != 0u) {
        IMFMediaType_SetUINT32(output_type, &MF_MT_MPEG2_PROFILE, profile);
    }
    result = IMFTransform_SetOutputType(encoder->transform, encoder->output_stream, output_type, 0);
    IMFMediaType_Release(output_type);
    if (FAILED(result)) {
        return result;
    }
    IMFMediaType *input_type = NULL;
    result = bh_video_type(desc, &MFVideoFormat_NV12, &input_type);
    if (FAILED(result)) {
        return result;
    }
    result = IMFTransform_SetInputType(encoder->transform, encoder->input_stream, input_type, 0);
    if (SUCCEEDED(result)) {
        result = bh_video_allocator(encoder, input_type);
    }
    IMFMediaType_Release(input_type);
    if (SUCCEEDED(result)) {
        result = IMFTransform_GetOutputStreamInfo(encoder->transform, encoder->output_stream, &encoder->output_info);
    }
    if (SUCCEEDED(result)) {
        result = IMFTransform_QueryInterface(encoder->transform, &IID_IMFMediaEventGenerator, (void **)&encoder->events);
    }
    if (SUCCEEDED(result)) {
        result = IMFTransform_ProcessMessage(encoder->transform, MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0);
    }
    if (SUCCEEDED(result)) {
        result = IMFTransform_ProcessMessage(encoder->transform, MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0);
    }
    return result;
}

static void bh_video_error(const BhVideoEncoder *encoder, HRESULT result) {
    bh_win_event(BH_EV_ENCODER_ERROR, (uint32_t)result, encoder->handle, 0u);
}

static void bh_video_send_drain_locked(BhVideoEncoder *encoder) {
    IMFTransform_ProcessMessage(encoder->transform, MFT_MESSAGE_NOTIFY_END_OF_STREAM, 0);
    IMFTransform_ProcessMessage(encoder->transform, MFT_MESSAGE_COMMAND_DRAIN, 0);
}

static void bh_video_feed_locked(BhVideoEncoder *encoder) {
    while (encoder->need_input > 0u && encoder->pending_count > 0u) {
        BhPendingFrame frame = encoder->pending[encoder->pending_first];
        encoder->pending_first = (encoder->pending_first + 1u) % BH_PENDING_FRAMES;
        encoder->pending_count -= 1u;
        if (frame.keyframe) {
            bh_codec_set_u32(encoder->codec_api, &CODECAPI_AVEncVideoForceKeyFrame, 1u);
        }
        HRESULT result = IMFTransform_ProcessInput(encoder->transform, encoder->input_stream, frame.sample, 0);
        IMFSample_Release(frame.sample);
        if (SUCCEEDED(result)) {
            encoder->need_input -= 1u;
        } else {
            bh_video_error(encoder, result);
        }
        if (encoder->draining && encoder->pending_count == 0u) {
            bh_video_send_drain_locked(encoder);
        }
    }
}

uint32_t bh_win_av1_has_sequence_header(const uint8_t *data, size_t size) {
    size_t at = 0u;
    while (data != NULL && at < size) {
        uint8_t header = data[at++];
        if ((header & 0x80u) != 0u) {
            return 0u;
        }
        uint32_t type = (header >> 3) & 0x0fu;
        bool sized = (header & 0x02u) != 0u;
        if ((header & 0x04u) != 0u) {
            if (at >= size) {
                return 0u;
            }
            at += 1u;
        }
        uint64_t payload = 0u;
        bool terminated = !sized;
        for (uint32_t shift = 0u; shift < 56u && at < size && !terminated; shift += 7u) {
            uint8_t byte = data[at++];
            payload |= (uint64_t)(byte & 0x7fu) << shift;
            terminated = (byte & 0x80u) == 0u;
        }
        if (!terminated || payload > size - at) {
            return 0u;
        }
        if (type == BH_AV1_OBU_SEQUENCE_HEADER) {
            return (sized ? payload > 0u : at < size) ? 1u : 0u;
        }
        if (!sized || type != BH_AV1_OBU_TEMPORAL_DELIMITER) {
            return 0u;
        }
        at += (size_t)payload;
    }
    return 0u;
}

static bool bh_has_parameter_sets(const uint8_t *data, size_t size, uint32_t codec) {
    if (codec == BH_CODEC_AV1) {
        return bh_win_av1_has_sequence_header(data, size) != 0u;
    }
    for (size_t i = 0; i + 3u < size; ++i) {
        if (data[i] != 0u || data[i + 1u] != 0u || data[i + 2u] != 1u) {
            continue;
        }
        uint8_t header = data[i + 3u];
        uint32_t type = codec == BH_CODEC_HEVC ? (uint32_t)((header >> 1) & 0x3fu) : (uint32_t)(header & 0x1fu);
        bool parameters = codec == BH_CODEC_HEVC ? type == 32u || type == 33u : type == 7u;
        bool slice = codec == BH_CODEC_HEVC ? type < 32u : type >= 1u && type <= 5u;
        if (parameters) {
            return true;
        }
        if (slice) {
            return false;
        }
    }
    return false;
}

static void bh_video_emit_locked(BhVideoEncoder *encoder, IMFSample *sample) {
    LONGLONG time = 0;
    IMFSample_GetSampleTime(sample, &time);
    UINT64 decode_time = 0;
    if (FAILED(IMFSample_GetUINT64(sample, &MFSampleExtension_DecodeTimestamp, &decode_time))) {
        decode_time = (UINT64)time;
    }
    UINT32 clean_point = 0;
    IMFSample_GetUINT32(sample, &MFSampleExtension_CleanPoint, &clean_point);
    IMFMediaBuffer *buffer = NULL;
    if (FAILED(IMFSample_ConvertToContiguousBuffer(sample, &buffer))) {
        return;
    }
    BYTE *data = NULL;
    DWORD size = 0;
    if (SUCCEEDED(IMFMediaBuffer_Lock(buffer, &data, NULL, &size))) {
        UINT8 *header = NULL;
        UINT32 header_size = 0;
        if (clean_point && !bh_has_parameter_sets(data, size, encoder->codec)) {
            IMFMediaType *type = NULL;
            if (SUCCEEDED(IMFTransform_GetOutputCurrentType(encoder->transform, encoder->output_stream, &type))) {
                if (FAILED(IMFMediaType_GetAllocatedBlob(type, &MF_MT_MPEG_SEQUENCE_HEADER, &header, &header_size))) {
                    header = NULL;
                    header_size = 0;
                }
                IMFMediaType_Release(type);
            }
        }
        BhPacket packet = {0};
        packet.encoder = encoder->handle;
        packet.pts_ns = time * 100;
        packet.dts_ns = (int64_t)decode_time * 100;
        packet.flags = clean_point ? BH_PACKET_FLAG_KEYFRAME : 0u;
        const UINT8 *prefix = header;
        size_t prefix_size = header_size;
        if (encoder->codec == BH_CODEC_AV1 && prefix_size > BH_AV1_CONFIG_RECORD_BYTES && prefix[0] == BH_AV1_CONFIG_RECORD_MARKER) {
            prefix += BH_AV1_CONFIG_RECORD_BYTES;
            prefix_size -= BH_AV1_CONFIG_RECORD_BYTES;
        }
        if (!bh_queue_push(encoder->queue, packet, prefix, prefix_size, data, size)) {
            encoder->keyframe_requested = true;
            bh_video_error(encoder, HRESULT_FROM_WIN32(ERROR_BUFFER_OVERFLOW));
        }
        CoTaskMemFree(header);
        IMFMediaBuffer_Unlock(buffer);
    }
    IMFMediaBuffer_Release(buffer);
}

static void bh_video_pull_locked(BhVideoEncoder *encoder) {
    MFT_OUTPUT_DATA_BUFFER output = {0};
    output.dwStreamID = encoder->output_stream;
    if ((encoder->output_info.dwFlags & (MFT_OUTPUT_STREAM_PROVIDES_SAMPLES | MFT_OUTPUT_STREAM_CAN_PROVIDE_SAMPLES)) == 0u) {
        IMFMediaBuffer *buffer = NULL;
        if (FAILED(MFCreateSample(&output.pSample)) || FAILED(MFCreateMemoryBuffer(encoder->output_info.cbSize, &buffer))) {
            BH_RELEASE(output.pSample);
            return;
        }
        IMFSample_AddBuffer(output.pSample, buffer);
        IMFMediaBuffer_Release(buffer);
    }
    DWORD status = 0;
    HRESULT result = IMFTransform_ProcessOutput(encoder->transform, 0, 1, &output, &status);
    if (result == MF_E_TRANSFORM_STREAM_CHANGE) {
        IMFMediaType *type = NULL;
        if (SUCCEEDED(IMFTransform_GetOutputAvailableType(encoder->transform, encoder->output_stream, 0, &type))) {
            IMFTransform_SetOutputType(encoder->transform, encoder->output_stream, type, 0);
            IMFMediaType_Release(type);
        }
    } else if (SUCCEEDED(result) && output.pSample != NULL) {
        bh_video_emit_locked(encoder, output.pSample);
    } else if (FAILED(result)) {
        bh_video_error(encoder, result);
    }
    BH_RELEASE(output.pEvents);
    BH_RELEASE(output.pSample);
}

static HRESULT STDMETHODCALLTYPE bh_callback_query(IMFAsyncCallback *self, REFIID id, void **out) {
    if (IsEqualIID(id, &IID_IUnknown) || IsEqualIID(id, &IID_IMFAsyncCallback)) {
        *out = self;
        IMFAsyncCallback_AddRef(self);
        return S_OK;
    }
    *out = NULL;
    return E_NOINTERFACE;
}

static ULONG STDMETHODCALLTYPE bh_callback_add_reference(IMFAsyncCallback *self) {
    BhVideoEncoder *encoder = (BhVideoEncoder *)self;
    return (ULONG)(atomic_fetch_add_explicit(&encoder->references, 1, memory_order_relaxed) + 1);
}

static ULONG STDMETHODCALLTYPE bh_callback_release(IMFAsyncCallback *self) {
    BhVideoEncoder *encoder = (BhVideoEncoder *)self;
    long left = atomic_fetch_sub_explicit(&encoder->references, 1, memory_order_acq_rel) - 1;
    if (left == 0) {
        DeleteCriticalSection(&encoder->lock);
        if (encoder->drained != NULL) {
            CloseHandle(encoder->drained);
        }
        free(encoder);
    }
    return (ULONG)left;
}

static HRESULT STDMETHODCALLTYPE bh_callback_parameters(IMFAsyncCallback *self, DWORD *flags, DWORD *queue) {
    (void)self;
    (void)flags;
    (void)queue;
    return E_NOTIMPL;
}

static HRESULT STDMETHODCALLTYPE bh_callback_invoke(IMFAsyncCallback *self, IMFAsyncResult *async_result) {
    BhVideoEncoder *encoder = (BhVideoEncoder *)self;
    EnterCriticalSection(&encoder->lock);
    IMFMediaEvent *event = NULL;
    if (encoder->events != NULL && SUCCEEDED(IMFMediaEventGenerator_EndGetEvent(encoder->events, async_result, &event))) {
        MediaEventType type = MEUnknown;
        HRESULT status = S_OK;
        IMFMediaEvent_GetType(event, &type);
        IMFMediaEvent_GetStatus(event, &status);
        if (FAILED(status)) {
            bh_video_error(encoder, status);
        } else if (type == METransformNeedInput) {
            encoder->need_input += 1u;
            bh_video_feed_locked(encoder);
        } else if (type == METransformHaveOutput) {
            bh_video_pull_locked(encoder);
        } else if (type == METransformDrainComplete) {
            SetEvent(encoder->drained);
        }
        IMFMediaEvent_Release(event);
        IMFMediaEventGenerator_BeginGetEvent(encoder->events, self, NULL);
    }
    LeaveCriticalSection(&encoder->lock);
    return S_OK;
}

static IMFAsyncCallbackVtbl g_callback_table = {
    bh_callback_query,
    bh_callback_add_reference,
    bh_callback_release,
    bh_callback_parameters,
    bh_callback_invoke,
};

static void bh_video_drain(BhVideoEncoder *encoder) {
    EnterCriticalSection(&encoder->lock);
    if (encoder->transform == NULL) {
        LeaveCriticalSection(&encoder->lock);
        return;
    }
    ResetEvent(encoder->drained);
    encoder->draining = true;
    if (encoder->pending_count == 0u) {
        bh_video_send_drain_locked(encoder);
    }
    LeaveCriticalSection(&encoder->lock);
    WaitForSingleObject(encoder->drained, BH_DRAIN_TIMEOUT_MS);
    EnterCriticalSection(&encoder->lock);
    encoder->draining = false;
    encoder->need_input = 0u;
    LeaveCriticalSection(&encoder->lock);
}

static void bh_video_destroy(BhVideoEncoder *encoder) {
    uint32_t queue = encoder->queue;
    bh_gfx_remove_encoder_target(encoder->target);
    bh_video_drain(encoder);
    EnterCriticalSection(&encoder->lock);
    encoder->closing = true;
    while (encoder->pending_count > 0u) {
        IMFSample_Release(encoder->pending[encoder->pending_first].sample);
        encoder->pending_first = (encoder->pending_first + 1u) % BH_PENDING_FRAMES;
        encoder->pending_count -= 1u;
    }
    IMFTransform *transform = encoder->transform;
    if (transform != NULL) {
        IMFTransform_AddRef(transform);
    }
    LeaveCriticalSection(&encoder->lock);
    if (transform != NULL) {
        IMFTransform_ProcessMessage(transform, MFT_MESSAGE_NOTIFY_END_STREAMING, 0);
        IMFShutdown *shutdown = NULL;
        if (SUCCEEDED(IMFTransform_QueryInterface(transform, &IID_IMFShutdown, (void **)&shutdown))) {
            IMFShutdown_Shutdown(shutdown);
            IMFShutdown_Release(shutdown);
        }
        IMFTransform_Release(transform);
    }
    EnterCriticalSection(&encoder->lock);
    bh_video_release_transform(encoder);
    LeaveCriticalSection(&encoder->lock);
    IMFAsyncCallback_Release(&encoder->callback);
    bh_encoder_retire(queue);
}

uint64_t bh_venc_open(const BhVideoEncDesc *desc) {
    if (desc == NULL || desc->w == 0u || desc->h == 0u || (desc->w & 1u) != 0u || (desc->h & 1u) != 0u ||
        desc->fps_num == 0u || desc->fps_den == 0u || desc->bitrate_kbps == 0u) {
        bh_common_set_error("video encoder needs even dimensions, a frame rate and a bitrate");
        return 0u;
    }
    if (desc->codec != BH_CODEC_H264 && desc->codec != BH_CODEC_HEVC && desc->codec != BH_CODEC_AV1) {
        bh_common_set_error("only H.264, HEVC and AV1 are implemented on windows");
        return 0u;
    }
    if (desc->backend == BH_BACKEND_VIDEOTOOLBOX || desc->backend == BH_BACKEND_SOFTWARE) {
        bh_common_set_error("encoder backend is not available on windows");
        return 0u;
    }
    if (!bh_gfx_ensure_device() || !bh_media_foundation_start() || !bh_platform_device_manager() || !bh_encoder_admit(desc->queue)) {
        return 0u;
    }
    uint32_t wanted_vendor = desc->backend == BH_BACKEND_NVENC ? BH_VENDOR_NVIDIA
                             : desc->backend == BH_BACKEND_AMF ? BH_VENDOR_AMD
                             : desc->backend == BH_BACKEND_QSV ? BH_VENDOR_INTEL
                                                               : 0u;
    BhVideoEncoder *encoder = (BhVideoEncoder *)calloc(1, sizeof(BhVideoEncoder));
    if (encoder == NULL) {
        bh_encoder_retire(desc->queue);
        return 0u;
    }
    encoder->callback.lpVtbl = &g_callback_table;
    atomic_store_explicit(&encoder->references, 1, memory_order_relaxed);
    InitializeCriticalSection(&encoder->lock);
    encoder->drained = CreateEventW(NULL, TRUE, FALSE, NULL);
    encoder->codec = desc->codec;
    encoder->queue = desc->queue;
    encoder->width = desc->w;
    encoder->height = desc->h;
    encoder->fps_num = desc->fps_num;
    encoder->fps_den = desc->fps_den;
    encoder->last_time = -1;

    const GUID *subtype = bh_codec_subtype(desc->codec);
    IMFActivate **activates = NULL;
    uint32_t count = 0u;
    HRESULT result = bh_hardware_encoders(subtype, &activates, &count);
    result = SUCCEEDED(result) ? MF_E_TOPO_CODEC_NOT_FOUND : result;
    bool configured = false;
    for (uint32_t round = 0; round < 2u && !configured; ++round) {
        for (uint32_t i = 0; i < count && !configured; ++i) {
            uint32_t vendor = bh_activate_vendor(activates[i]);
            bool matches_device = vendor == bh_gfx_vendor();
            if ((wanted_vendor != 0u && vendor != wanted_vendor) || matches_device != (round == 0u)) {
                continue;
            }
            result = bh_video_configure(encoder, activates[i], desc, subtype);
            configured = SUCCEEDED(result);
            if (!configured) {
                bh_video_release_transform(encoder);
            }
        }
    }
    bh_activates_free(activates, count);
    if (!configured) {
        bh_win_fail("hardware video encoder", result);
        IMFAsyncCallback_Release(&encoder->callback);
        bh_encoder_retire(desc->queue);
        return 0u;
    }
    encoder->handle = bh_handle_add(BH_HANDLE_VIDEO_ENCODER, encoder);
    if (encoder->handle == 0u) {
        bh_video_destroy(encoder);
        return 0u;
    }
    result = IMFMediaEventGenerator_BeginGetEvent(encoder->events, &encoder->callback, NULL);
    if (FAILED(result)) {
        bh_handle_take(encoder->handle, BH_HANDLE_VIDEO_ENCODER);
        bh_video_destroy(encoder);
        bh_win_fail("encoder event loop", result);
        return 0u;
    }
    return encoder->handle;
}

uint64_t bh_venc_target(uint64_t encoder_handle) {
    bh_media_lock_shared();
    BhVideoEncoder *encoder = (BhVideoEncoder *)bh_handle_get(encoder_handle, BH_HANDLE_VIDEO_ENCODER);
    uint64_t target = 0u;
    if (encoder != NULL) {
        EnterCriticalSection(&encoder->lock);
        if (encoder->target == 0u) {
            encoder->target = bh_gfx_add_encoder_target(encoder, encoder->width, encoder->height);
        }
        target = encoder->target;
        LeaveCriticalSection(&encoder->lock);
    }
    bh_media_unlock_shared();
    return target;
}

uint32_t bh_venc_control(uint64_t encoder_handle, uint32_t op, uint64_t value) {
    bh_media_lock_shared();
    BhVideoEncoder *encoder = (BhVideoEncoder *)bh_handle_get(encoder_handle, BH_HANDLE_VIDEO_ENCODER);
    uint32_t done = 0u;
    if (encoder != NULL) {
        if (op == BH_VENC_OP_DRAIN) {
            bh_video_drain(encoder);
        }
        EnterCriticalSection(&encoder->lock);
        if (op == BH_VENC_OP_KEYFRAME) {
            encoder->keyframe_requested = true;
            done = 1u;
        } else if (op == BH_VENC_OP_BITRATE_KBPS && value != 0u && encoder->codec_api != NULL) {
            bh_codec_set_u32(encoder->codec_api, &CODECAPI_AVEncCommonMeanBitRate, (uint32_t)value * 1000u);
            done = 1u;
        } else if (op == BH_VENC_OP_DRAIN && encoder->transform != NULL) {
            IMFTransform_ProcessMessage(encoder->transform, MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0);
            done = 1u;
        }
        LeaveCriticalSection(&encoder->lock);
    }
    bh_media_unlock_shared();
    return done;
}

IMFSample *bh_venc_acquire_surface(BhVideoEncoder *encoder, ID3D11Texture2D **texture_out, uint32_t *slice_out) {
    IMFSample *sample = NULL;
    if (encoder == NULL || encoder->allocator == NULL ||
        FAILED(IMFVideoSampleAllocatorEx_AllocateSample(encoder->allocator, &sample))) {
        return NULL;
    }
    IMFMediaBuffer *buffer = NULL;
    IMFDXGIBuffer *surface = NULL;
    HRESULT result = IMFSample_GetBufferByIndex(sample, 0, &buffer);
    if (SUCCEEDED(result)) {
        result = IMFMediaBuffer_QueryInterface(buffer, &IID_IMFDXGIBuffer, (void **)&surface);
    }
    if (SUCCEEDED(result)) {
        result = IMFDXGIBuffer_GetResource(surface, &IID_ID3D11Texture2D, (void **)texture_out);
    }
    if (SUCCEEDED(result)) {
        UINT slice = 0;
        IMFDXGIBuffer_GetSubresourceIndex(surface, &slice);
        *slice_out = slice;
        IMF2DBuffer *planar = NULL;
        if (SUCCEEDED(IMFMediaBuffer_QueryInterface(buffer, &IID_IMF2DBuffer, (void **)&planar))) {
            DWORD length = 0;
            IMF2DBuffer_GetContiguousLength(planar, &length);
            IMFMediaBuffer_SetCurrentLength(buffer, length);
            IMF2DBuffer_Release(planar);
        }
    }
    BH_RELEASE(surface);
    BH_RELEASE(buffer);
    if (FAILED(result)) {
        IMFSample_Release(sample);
        return NULL;
    }
    return sample;
}

void bh_venc_discard_surface(IMFSample *sample) {
    if (sample != NULL) {
        IMFSample_Release(sample);
    }
}

uint32_t bh_venc_commit_surface(BhVideoEncoder *encoder, IMFSample *sample, uint64_t pts_ns, bool keyframe) {
    uint32_t dropped = 0u;
    EnterCriticalSection(&encoder->lock);
    if (encoder->closing || encoder->transform == NULL || encoder->draining) {
        IMFSample_Release(sample);
        LeaveCriticalSection(&encoder->lock);
        return 1u;
    }
    LONGLONG time = (LONGLONG)(pts_ns / 100u);
    if (time <= encoder->last_time) {
        time = encoder->last_time + 1;
    }
    encoder->last_time = time;
    IMFSample_SetSampleTime(sample, time);
    IMFSample_SetSampleDuration(sample, 10000000ll * encoder->fps_den / encoder->fps_num);
    if (encoder->pending_count == BH_PENDING_FRAMES) {
        IMFSample_Release(encoder->pending[encoder->pending_first].sample);
        encoder->pending_first = (encoder->pending_first + 1u) % BH_PENDING_FRAMES;
        encoder->pending_count -= 1u;
        dropped = 1u;
    }
    BhPendingFrame *frame = &encoder->pending[(encoder->pending_first + encoder->pending_count) % BH_PENDING_FRAMES];
    frame->sample = sample;
    frame->keyframe = keyframe || encoder->keyframe_requested;
    encoder->keyframe_requested = false;
    encoder->pending_count += 1u;
    bh_video_feed_locked(encoder);
    LeaveCriticalSection(&encoder->lock);
    return dropped;
}

static uint32_t bh_aac_byte_rate(uint32_t bitrate_kbps) {
    static const uint32_t rates[] = {12000u, 16000u, 20000u, 24000u};
    uint32_t wanted = bitrate_kbps * 125u;
    uint32_t best = rates[0];
    for (uint32_t i = 1; i < 4u; ++i) {
        uint32_t current = rates[i] > wanted ? rates[i] - wanted : wanted - rates[i];
        uint32_t previous = best > wanted ? best - wanted : wanted - best;
        if (current < previous) {
            best = rates[i];
        }
    }
    return best;
}

static HRESULT bh_audio_type(const BhAudioEncDesc *desc, const GUID *subtype, IMFMediaType **type_out) {
    IMFMediaType *type = NULL;
    HRESULT result = MFCreateMediaType(&type);
    if (FAILED(result)) {
        return result;
    }
    IMFMediaType_SetGUID(type, &MF_MT_MAJOR_TYPE, &MFMediaType_Audio);
    IMFMediaType_SetGUID(type, &MF_MT_SUBTYPE, subtype);
    IMFMediaType_SetUINT32(type, &MF_MT_AUDIO_BITS_PER_SAMPLE, 16);
    IMFMediaType_SetUINT32(type, &MF_MT_AUDIO_SAMPLES_PER_SECOND, desc->rate);
    IMFMediaType_SetUINT32(type, &MF_MT_AUDIO_NUM_CHANNELS, desc->channels);
    *type_out = type;
    return S_OK;
}

static void bh_audio_encoder_destroy(BhAudioEncoder *encoder) {
    uint32_t queue = encoder->queue;
    BH_RELEASE(encoder->transform);
    free(encoder);
    bh_encoder_retire(queue);
}

uint64_t bh_aenc_open(const BhAudioEncDesc *desc) {
    if (desc == NULL || desc->codec != BH_CODEC_AAC || (desc->rate != 44100u && desc->rate != 48000u) ||
        desc->channels == 0u || desc->channels > 2u) {
        bh_common_set_error("audio encoder supports AAC at 44100 or 48000 Hz, mono or stereo");
        return 0u;
    }
    if (!bh_media_foundation_start() || !bh_encoder_admit(desc->queue)) {
        return 0u;
    }
    BhAudioEncoder *encoder = (BhAudioEncoder *)calloc(1, sizeof(BhAudioEncoder));
    if (encoder == NULL) {
        bh_encoder_retire(desc->queue);
        return 0u;
    }
    encoder->rate = desc->rate;
    encoder->channels = desc->channels;
    encoder->track = desc->track;
    encoder->queue = desc->queue;
    HRESULT result = CoCreateInstance(&CLSID_AACMFTEncoder, NULL, CLSCTX_INPROC_SERVER, &IID_IMFTransform,
                                      (void **)&encoder->transform);
    IMFMediaType *input_type = NULL;
    IMFMediaType *output_type = NULL;
    if (SUCCEEDED(result)) {
        result = bh_audio_type(desc, &MFAudioFormat_PCM, &input_type);
    }
    if (SUCCEEDED(result)) {
        result = bh_audio_type(desc, &MFAudioFormat_AAC, &output_type);
    }
    if (SUCCEEDED(result)) {
        IMFMediaType_SetUINT32(output_type, &MF_MT_AUDIO_AVG_BYTES_PER_SECOND, bh_aac_byte_rate(desc->bitrate_kbps));
        result = IMFTransform_SetInputType(encoder->transform, 0, input_type, 0);
    }
    if (SUCCEEDED(result)) {
        result = IMFTransform_SetOutputType(encoder->transform, 0, output_type, 0);
    }
    if (SUCCEEDED(result)) {
        result = IMFTransform_GetOutputStreamInfo(encoder->transform, 0, &encoder->output_info);
    }
    BH_RELEASE(input_type);
    BH_RELEASE(output_type);
    if (FAILED(result)) {
        bh_win_fail("AAC encoder", result);
        bh_audio_encoder_destroy(encoder);
        return 0u;
    }
    encoder->handle = bh_handle_add(BH_HANDLE_AUDIO_ENCODER, encoder);
    if (encoder->handle == 0u) {
        bh_audio_encoder_destroy(encoder);
        return 0u;
    }
    return encoder->handle;
}

static void bh_audio_encoder_pull(BhAudioEncoder *encoder) {
    for (;;) {
        MFT_OUTPUT_DATA_BUFFER output = {0};
        IMFMediaBuffer *buffer = NULL;
        if (FAILED(MFCreateSample(&output.pSample)) || FAILED(MFCreateMemoryBuffer(encoder->output_info.cbSize, &buffer))) {
            BH_RELEASE(output.pSample);
            return;
        }
        IMFSample_AddBuffer(output.pSample, buffer);
        DWORD status = 0;
        HRESULT result = IMFTransform_ProcessOutput(encoder->transform, 0, 1, &output, &status);
        BYTE *data = NULL;
        DWORD size = 0;
        if (SUCCEEDED(result) && SUCCEEDED(IMFMediaBuffer_Lock(buffer, &data, NULL, &size))) {
            LONGLONG time = 0;
            IMFSample_GetSampleTime(output.pSample, &time);
            BhPacket packet = {0};
            packet.encoder = encoder->handle;
            packet.pts_ns = time * 100;
            packet.dts_ns = time * 100;
            packet.flags = BH_PACKET_FLAG_KEYFRAME;
            packet.track = encoder->track;
            if (!bh_queue_push(encoder->queue, packet, NULL, 0u, data, size)) {
                bh_win_event(BH_EV_ENCODER_ERROR, (uint32_t)HRESULT_FROM_WIN32(ERROR_BUFFER_OVERFLOW), encoder->handle, 0u);
            }
            IMFMediaBuffer_Unlock(buffer);
        }
        IMFMediaBuffer_Release(buffer);
        BH_RELEASE(output.pEvents);
        BH_RELEASE(output.pSample);
        if (FAILED(result)) {
            return;
        }
    }
}

uint32_t bh_aenc_push(uint64_t encoder_handle, const float *pcm, size_t samples, uint64_t pts_ns) {
    bh_media_lock_shared();
    BhAudioEncoder *encoder = (BhAudioEncoder *)bh_handle_get(encoder_handle, BH_HANDLE_AUDIO_ENCODER);
    if (encoder == NULL || pcm == NULL || samples == 0u || samples % encoder->channels != 0u) {
        bh_media_unlock_shared();
        return 0u;
    }
    IMFSample *sample = NULL;
    IMFMediaBuffer *buffer = NULL;
    DWORD size = (DWORD)(samples * sizeof(int16_t));
    HRESULT result = MFCreateSample(&sample);
    if (SUCCEEDED(result)) {
        result = MFCreateMemoryBuffer(size, &buffer);
    }
    BYTE *data = NULL;
    if (SUCCEEDED(result)) {
        result = IMFMediaBuffer_Lock(buffer, &data, NULL, NULL);
    }
    if (SUCCEEDED(result)) {
        int16_t *converted = (int16_t *)data;
        for (size_t i = 0; i < samples; ++i) {
            float value = pcm[i] > 1.0f ? 1.0f : pcm[i] < -1.0f ? -1.0f : pcm[i];
            converted[i] = (int16_t)(value * 32767.0f);
        }
        IMFMediaBuffer_Unlock(buffer);
        IMFMediaBuffer_SetCurrentLength(buffer, size);
        IMFSample_AddBuffer(sample, buffer);
        IMFSample_SetSampleTime(sample, (LONGLONG)(pts_ns / 100u));
        IMFSample_SetSampleDuration(sample, (LONGLONG)(samples / encoder->channels) * 10000000ll / encoder->rate);
        result = IMFTransform_ProcessInput(encoder->transform, 0, sample, 0);
        if (result == MF_E_NOTACCEPTING) {
            bh_audio_encoder_pull(encoder);
            result = IMFTransform_ProcessInput(encoder->transform, 0, sample, 0);
        }
    }
    if (SUCCEEDED(result)) {
        bh_audio_encoder_pull(encoder);
    } else {
        bh_win_fail("AAC input", result);
    }
    BH_RELEASE(buffer);
    BH_RELEASE(sample);
    bh_media_unlock_shared();
    return SUCCEEDED(result) ? 1u : 0u;
}

static void bh_audio_encoder_finish(BhAudioEncoder *encoder) {
    IMFTransform_ProcessMessage(encoder->transform, MFT_MESSAGE_COMMAND_DRAIN, 0);
    bh_audio_encoder_pull(encoder);
    bh_audio_encoder_destroy(encoder);
}

void bh_enc_close(uint64_t encoder_handle) {
    bh_media_lock_exclusive();
    BhVideoEncoder *video = (BhVideoEncoder *)bh_handle_take(encoder_handle, BH_HANDLE_VIDEO_ENCODER);
    BhAudioEncoder *audio = (BhAudioEncoder *)bh_handle_take(encoder_handle, BH_HANDLE_AUDIO_ENCODER);
    bh_media_unlock_exclusive();
    if (video != NULL) {
        bh_video_destroy(video);
    }
    if (audio != NULL) {
        bh_audio_encoder_finish(audio);
    }
}

void bh_encoders_close_all(void) {
    for (;;) {
        bh_media_lock_exclusive();
        BhVideoEncoder *video = (BhVideoEncoder *)bh_handle_take_any(BH_HANDLE_VIDEO_ENCODER, NULL);
        BhAudioEncoder *audio = (BhAudioEncoder *)bh_handle_take_any(BH_HANDLE_AUDIO_ENCODER, NULL);
        bh_media_unlock_exclusive();
        if (video == NULL && audio == NULL) {
            break;
        }
        if (video != NULL) {
            bh_video_destroy(video);
        }
        if (audio != NULL) {
            bh_audio_encoder_finish(audio);
        }
    }
    bh_encoders_forget_caps();
    AcquireSRWLockExclusive(&g_platform_lock);
    BH_RELEASE(g_device_manager);
    g_managed_device = NULL;
    if (g_media_foundation_started && bh_workers_active() == 0u) {
        MFShutdown();
        g_media_foundation_started = false;
    }
    ReleaseSRWLockExclusive(&g_platform_lock);
}
