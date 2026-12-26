#include <initguid.h>
#include <mmdeviceapi.h>
#include <audioclient.h>
#include <audioclientactivationparams.h>
#include <avrt.h>
#include <functiondiscoverykeys_devpkey.h>
#include <ksmedia.h>
#include <process.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include "win_internal.h"

#define BH_AUDIO_RING_FRAMES (1u << 16)
#define BH_AUDIO_RING_MIN_SAMPLES (1u << 17)
#define BH_AUDIO_BUFFER_HNS 2000000
#define BH_AUDIO_POLL_MS 10u
#define BH_AUDIO_RETRY_MS 500u
#define BH_AUDIO_OPEN_TIMEOUT_MS 5000u
#define BH_AUDIO_CLOSE_TIMEOUT_MS 500u
#define BH_AUDIO_ACTIVATE_TIMEOUT_MS 3000u
#define BH_AUDIO_DEFAULT_RATE 48000u
#define BH_AUDIO_RENDER_PADDING_DIVISOR 25u
#define BH_AUDIO_RENDER_BACKLOG_DIVISOR 5u
#define BH_AUDIO_RENDER_KEPT_DIVISOR 10u
#define BH_AUDIO_MAX_CHANNELS 8u
#define BH_AUDIO_DEVICE_ID_CAP 256
#define BH_AUDIO_ANCHORS 1024u
#define BH_DEVICE_FLAG_DEFAULT 1u

DEFINE_GUID(bh_clsid_device_enumerator, 0xbcde0395, 0xe52f, 0x467c, 0x8e, 0x3d, 0xc4, 0x57, 0x92, 0x91, 0x69, 0x2e);
DEFINE_GUID(bh_iid_device_enumerator, 0xa95664d2, 0x9614, 0x4f35, 0xa7, 0x46, 0xde, 0x8d, 0xb6, 0x36, 0x17, 0xe6);
DEFINE_GUID(bh_iid_audio_client, 0x1cb9ad4c, 0xdbfa, 0x4c32, 0xb1, 0x78, 0xc2, 0xf5, 0x68, 0xa7, 0x03, 0xb2);
DEFINE_GUID(bh_iid_capture_client, 0xc8adbd64, 0xe71e, 0x48a0, 0xa4, 0xde, 0x18, 0x5c, 0x39, 0x5c, 0xd3, 0x17);
DEFINE_GUID(bh_iid_render_client, 0xf294acfc, 0x3146, 0x4483, 0xa7, 0xbf, 0xad, 0xdc, 0xa7, 0xc2, 0x60, 0xe2);
DEFINE_GUID(bh_iid_activation_handler, 0x41d949ab, 0x9862, 0x444a, 0x80, 0xf6, 0xc2, 0x61, 0x33, 0x4d, 0xa5, 0xeb);
DEFINE_GUID(bh_iid_agile_object, 0x94ea2b94, 0xe9cc, 0x49e0, 0xc0, 0xff, 0xee, 0x64, 0xca, 0x8f, 0x5b, 0x90);
DEFINE_GUID(bh_subtype_float, 0x00000003, 0x0000, 0x0010, 0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71);

typedef HRESULT(STDAPICALLTYPE *BhActivateAudioInterface)(LPCWSTR device, REFIID iid, PROPVARIANT *parameters,
                                                           IActivateAudioInterfaceCompletionHandler *handler,
                                                           IActivateAudioInterfaceAsyncOperation **operation);

typedef struct BhAudioActivation {
    IActivateAudioInterfaceCompletionHandler handler;
    _Atomic long references;
    HANDLE done;
    AUDIOCLIENT_ACTIVATION_PARAMS parameters;
    PROPVARIANT variant;
} BhAudioActivation;

typedef struct BhAudioStream {
    IAudioClient *client;
    IAudioCaptureClient *capture;
    IAudioRenderClient *render;
    UINT32 buffer_frames;
} BhAudioStream;

typedef struct BhAudioAnchor {
    uint64_t position;
    uint64_t pts_ns;
} BhAudioAnchor;

typedef struct BhAudioPort {
    BhPcmRing ring;
    uint32_t kind;
    uint32_t rate;
    uint32_t channels;
    wchar_t device_id[BH_AUDIO_DEVICE_ID_CAP];
    HANDLE thread;
    HANDLE stop;
    HANDLE ready;
    HANDLE data;
    HRESULT open_result;
    _Atomic long owners;
    DWORD process_id;
    SRWLOCK clock_lock;
    BhAudioAnchor anchors[BH_AUDIO_ANCHORS];
    uint64_t anchor_first;
    uint64_t anchor_end;
    uint64_t handle;
} BhAudioPort;

static HANDLE g_audio_wake;
static INIT_ONCE g_audio_wake_once = INIT_ONCE_STATIC_INIT;
static _Atomic bool g_audio_wake_pending;

static BOOL CALLBACK bh_audio_wake_init(PINIT_ONCE once, PVOID parameter, PVOID *context) {
    (void)once;
    (void)parameter;
    (void)context;
    g_audio_wake = CreateEventW(NULL, FALSE, FALSE, NULL);
    return g_audio_wake != NULL;
}

static bool bh_audio_wake_ready(void) {
    return InitOnceExecuteOnce(&g_audio_wake_once, bh_audio_wake_init, NULL, NULL) != FALSE;
}

static IMMDeviceEnumerator *bh_audio_enumerator(void) {
    IMMDeviceEnumerator *enumerator = NULL;
    if (FAILED(CoCreateInstance(&bh_clsid_device_enumerator, NULL, CLSCTX_ALL, &bh_iid_device_enumerator, (void **)&enumerator))) {
        return NULL;
    }
    return enumerator;
}

void bh_audio_enum_endpoints(uint32_t audio_kind, BhDevice *out, size_t cap, uint64_t *count) {
    if (audio_kind != BH_AUDIO_CAPTURE && audio_kind != BH_AUDIO_LOOPBACK && audio_kind != BH_AUDIO_RENDER) {
        return;
    }
    EDataFlow flow = audio_kind == BH_AUDIO_CAPTURE ? eCapture : eRender;
    IMMDeviceEnumerator *enumerator = bh_audio_enumerator();
    if (enumerator == NULL) {
        return;
    }
    wchar_t default_id[BH_AUDIO_DEVICE_ID_CAP] = {0};
    IMMDevice *preferred = NULL;
    if (SUCCEEDED(IMMDeviceEnumerator_GetDefaultAudioEndpoint(enumerator, flow, eConsole, &preferred))) {
        LPWSTR id = NULL;
        if (SUCCEEDED(IMMDevice_GetId(preferred, &id))) {
            lstrcpynW(default_id, id, BH_AUDIO_DEVICE_ID_CAP);
            CoTaskMemFree(id);
        }
        IMMDevice_Release(preferred);
    }
    IMMDeviceCollection *collection = NULL;
    UINT total = 0;
    if (SUCCEEDED(IMMDeviceEnumerator_EnumAudioEndpoints(enumerator, flow, DEVICE_STATE_ACTIVE, &collection))) {
        IMMDeviceCollection_GetCount(collection, &total);
    }
    for (UINT i = 0; i < total; ++i) {
        IMMDevice *device = NULL;
        if (FAILED(IMMDeviceCollection_Item(collection, i, &device))) {
            continue;
        }
        if (out != NULL && *count < cap) {
            BhDevice *entry = &out[*count];
            memset(entry, 0, sizeof(*entry));
            entry->id = (uint64_t)i + 1u;
            entry->kind = audio_kind;
            LPWSTR id = NULL;
            if (SUCCEEDED(IMMDevice_GetId(device, &id))) {
                bh_win_utf8(id, entry->uid, sizeof(entry->uid));
                entry->flags = lstrcmpW(id, default_id) == 0 ? BH_DEVICE_FLAG_DEFAULT : 0u;
                CoTaskMemFree(id);
            }
            IPropertyStore *properties = NULL;
            if (SUCCEEDED(IMMDevice_OpenPropertyStore(device, STGM_READ, &properties))) {
                PROPVARIANT name;
                PropVariantInit(&name);
                if (SUCCEEDED(IPropertyStore_GetValue(properties, &PKEY_Device_FriendlyName, &name)) && name.vt == VT_LPWSTR) {
                    bh_win_utf8(name.pwszVal, entry->name, sizeof(entry->name));
                }
                PropVariantClear(&name);
                IPropertyStore_Release(properties);
            }
        }
        *count += 1u;
        IMMDevice_Release(device);
    }
    BH_RELEASE(collection);
    IMMDeviceEnumerator_Release(enumerator);
}

static void bh_audio_stream_close(BhAudioStream *stream) {
    if (stream->client != NULL) {
        IAudioClient_Stop(stream->client);
    }
    BH_RELEASE(stream->capture);
    BH_RELEASE(stream->render);
    BH_RELEASE(stream->client);
}

static HRESULT STDMETHODCALLTYPE bh_activation_query(IActivateAudioInterfaceCompletionHandler *self, REFIID id, void **out) {
    if (IsEqualIID(id, &IID_IUnknown) || IsEqualIID(id, &bh_iid_activation_handler) || IsEqualIID(id, &bh_iid_agile_object)) {
        *out = self;
        IActivateAudioInterfaceCompletionHandler_AddRef(self);
        return S_OK;
    }
    *out = NULL;
    return E_NOINTERFACE;
}

static ULONG STDMETHODCALLTYPE bh_activation_add_reference(IActivateAudioInterfaceCompletionHandler *self) {
    BhAudioActivation *activation = (BhAudioActivation *)self;
    return (ULONG)(atomic_fetch_add_explicit(&activation->references, 1, memory_order_relaxed) + 1);
}

static ULONG STDMETHODCALLTYPE bh_activation_release(IActivateAudioInterfaceCompletionHandler *self) {
    BhAudioActivation *activation = (BhAudioActivation *)self;
    long left = atomic_fetch_sub_explicit(&activation->references, 1, memory_order_acq_rel) - 1;
    if (left == 0) {
        if (activation->done != NULL) {
            CloseHandle(activation->done);
        }
        free(activation);
    }
    return (ULONG)left;
}

static HRESULT STDMETHODCALLTYPE bh_activation_completed(IActivateAudioInterfaceCompletionHandler *self,
                                                         IActivateAudioInterfaceAsyncOperation *operation) {
    (void)operation;
    SetEvent(((BhAudioActivation *)self)->done);
    return S_OK;
}

static IActivateAudioInterfaceCompletionHandlerVtbl g_activation_table = {
    bh_activation_query,
    bh_activation_add_reference,
    bh_activation_release,
    bh_activation_completed,
};

static BOOL CALLBACK bh_audio_resolve_activate(PINIT_ONCE once, PVOID parameter, PVOID *context) {
    (void)once;
    (void)parameter;
    HMODULE module = LoadLibraryExW(L"mmdevapi.dll", NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
    *context = module != NULL ? (PVOID)GetProcAddress(module, "ActivateAudioInterfaceAsync") : NULL;
    return TRUE;
}

static HRESULT bh_audio_activate_process(const BhAudioPort *port, IAudioClient **client_out) {
    static INIT_ONCE once = INIT_ONCE_STATIC_INIT;
    PVOID resolved = NULL;
    InitOnceExecuteOnce(&once, bh_audio_resolve_activate, NULL, &resolved);
    BhActivateAudioInterface activate = (BhActivateAudioInterface)resolved;
    if (activate == NULL) {
        return HRESULT_FROM_WIN32(ERROR_PROC_NOT_FOUND);
    }
    BhAudioActivation *activation = (BhAudioActivation *)calloc(1, sizeof(BhAudioActivation));
    if (activation == NULL) {
        return E_OUTOFMEMORY;
    }
    activation->handler.lpVtbl = &g_activation_table;
    atomic_store_explicit(&activation->references, 1, memory_order_relaxed);
    activation->done = CreateEventW(NULL, TRUE, FALSE, NULL);
    if (activation->done == NULL) {
        HRESULT event_result = HRESULT_FROM_WIN32(GetLastError());
        IActivateAudioInterfaceCompletionHandler_Release(&activation->handler);
        return event_result;
    }
    activation->parameters.ActivationType = AUDIOCLIENT_ACTIVATION_TYPE_PROCESS_LOOPBACK;
    activation->parameters.ProcessLoopbackParams.TargetProcessId = port->process_id;
    activation->parameters.ProcessLoopbackParams.ProcessLoopbackMode = PROCESS_LOOPBACK_MODE_INCLUDE_TARGET_PROCESS_TREE;
    activation->variant.vt = VT_BLOB;
    activation->variant.blob.cbSize = sizeof(activation->parameters);
    activation->variant.blob.pBlobData = (BYTE *)&activation->parameters;

    IActivateAudioInterfaceAsyncOperation *operation = NULL;
    HRESULT result = activate(VIRTUAL_AUDIO_DEVICE_PROCESS_LOOPBACK, &bh_iid_audio_client, &activation->variant,
                              &activation->handler, &operation);
    if (SUCCEEDED(result)) {
        HANDLE events[2] = {port->stop, activation->done};
        DWORD woke = WaitForMultipleObjects(2, events, FALSE, BH_AUDIO_ACTIVATE_TIMEOUT_MS);
        result = woke == WAIT_OBJECT_0 + 1u ? S_OK : HRESULT_FROM_WIN32(ERROR_TIMEOUT);
    }
    IUnknown *activated = NULL;
    if (SUCCEEDED(result)) {
        HRESULT activation_result = E_FAIL;
        result = IActivateAudioInterfaceAsyncOperation_GetActivateResult(operation, &activation_result, &activated);
        if (SUCCEEDED(result)) {
            result = activation_result;
        }
    }
    if (SUCCEEDED(result) && activated == NULL) {
        result = E_NOINTERFACE;
    }
    if (SUCCEEDED(result)) {
        result = IUnknown_QueryInterface(activated, &bh_iid_audio_client, (void **)client_out);
    }
    BH_RELEASE(activated);
    BH_RELEASE(operation);
    IActivateAudioInterfaceCompletionHandler_Release(&activation->handler);
    return result;
}

static HRESULT bh_audio_activate_endpoint(const BhAudioPort *port, IAudioClient **client_out) {
    IMMDeviceEnumerator *enumerator = bh_audio_enumerator();
    if (enumerator == NULL) {
        return E_FAIL;
    }
    EDataFlow flow = port->kind == BH_AUDIO_CAPTURE ? eCapture : eRender;
    IMMDevice *device = NULL;
    HRESULT result = port->device_id[0] != L'\0'
                         ? IMMDeviceEnumerator_GetDevice(enumerator, port->device_id, &device)
                         : IMMDeviceEnumerator_GetDefaultAudioEndpoint(enumerator, flow, eConsole, &device);
    IMMDeviceEnumerator_Release(enumerator);
    if (FAILED(result)) {
        return result;
    }
    result = IMMDevice_Activate(device, &bh_iid_audio_client, CLSCTX_ALL, NULL, (void **)client_out);
    IMMDevice_Release(device);
    return result;
}

static HRESULT bh_audio_stream_open(BhAudioPort *port, BhAudioStream *stream) {
    HRESULT result = port->kind == BH_AUDIO_APP_TAP ? bh_audio_activate_process(port, &stream->client)
                                                    : bh_audio_activate_endpoint(port, &stream->client);
    if (FAILED(result)) {
        return result;
    }
    if (port->rate == 0u) {
        WAVEFORMATEX *mix = NULL;
        result = IAudioClient_GetMixFormat(stream->client, &mix);
        if (FAILED(result)) {
            return result;
        }
        port->rate = mix->nSamplesPerSec;
        CoTaskMemFree(mix);
    }
    WAVEFORMATEXTENSIBLE format = {0};
    format.Format.wFormatTag = WAVE_FORMAT_EXTENSIBLE;
    format.Format.nChannels = (WORD)port->channels;
    format.Format.nSamplesPerSec = port->rate;
    format.Format.wBitsPerSample = 32;
    format.Format.nBlockAlign = (WORD)(port->channels * sizeof(float));
    format.Format.nAvgBytesPerSec = port->rate * format.Format.nBlockAlign;
    format.Format.cbSize = sizeof(WAVEFORMATEXTENSIBLE) - sizeof(WAVEFORMATEX);
    format.Samples.wValidBitsPerSample = 32;
    format.dwChannelMask = port->channels == 1u ? SPEAKER_FRONT_CENTER : port->channels == 2u ? (SPEAKER_FRONT_LEFT | SPEAKER_FRONT_RIGHT) : 0u;
    format.SubFormat = bh_subtype_float;
    DWORD flags = AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY | AUDCLNT_STREAMFLAGS_EVENTCALLBACK;
    if (port->kind == BH_AUDIO_LOOPBACK || port->kind == BH_AUDIO_APP_TAP) {
        flags |= AUDCLNT_STREAMFLAGS_LOOPBACK;
    }
    result = IAudioClient_Initialize(stream->client, AUDCLNT_SHAREMODE_SHARED, flags, BH_AUDIO_BUFFER_HNS, 0, &format.Format, NULL);
    if (SUCCEEDED(result)) {
        result = IAudioClient_SetEventHandle(stream->client, port->data);
    }
    if (SUCCEEDED(result) && port->kind == BH_AUDIO_RENDER) {
        result = IAudioClient_GetBufferSize(stream->client, &stream->buffer_frames);
        if (SUCCEEDED(result)) {
            result = IAudioClient_GetService(stream->client, &bh_iid_render_client, (void **)&stream->render);
        }
    } else if (SUCCEEDED(result)) {
        result = IAudioClient_GetService(stream->client, &bh_iid_capture_client, (void **)&stream->capture);
    }
    if (SUCCEEDED(result)) {
        result = IAudioClient_Start(stream->client);
    }
    return result;
}

static void bh_audio_mark(BhAudioPort *port, uint64_t position, uint64_t pts_ns) {
    AcquireSRWLockExclusive(&port->clock_lock);
    if (port->anchor_end - port->anchor_first == BH_AUDIO_ANCHORS) {
        port->anchor_first += 1u;
    }
    BhAudioAnchor *anchor = &port->anchors[port->anchor_end % BH_AUDIO_ANCHORS];
    anchor->position = position;
    anchor->pts_ns = pts_ns;
    port->anchor_end += 1u;
    ReleaseSRWLockExclusive(&port->clock_lock);
}

static uint64_t bh_audio_time_of(BhAudioPort *port, uint64_t position) {
    AcquireSRWLockExclusive(&port->clock_lock);
    while (port->anchor_first + 1u < port->anchor_end &&
           port->anchors[(port->anchor_first + 1u) % BH_AUDIO_ANCHORS].position <= position) {
        port->anchor_first += 1u;
    }
    BhAudioAnchor anchor = port->anchors[port->anchor_first % BH_AUDIO_ANCHORS];
    ReleaseSRWLockExclusive(&port->clock_lock);
    int64_t offset_frames = ((int64_t)position - (int64_t)anchor.position) / (int64_t)port->channels;
    return (uint64_t)((int64_t)anchor.pts_ns + offset_frames * 1000000000ll / (int64_t)port->rate);
}

static void bh_audio_store(BhAudioPort *port, const float *pcm, size_t frames, uint64_t pts_ns) {
    uint64_t write_position = atomic_load_explicit(&port->ring.write_pos, memory_order_relaxed);
    uint64_t read_position = atomic_load_explicit(&port->ring.read_pos, memory_order_acquire);
    size_t free_samples = port->ring.capacity_mask + 1u - (size_t)(write_position - read_position);
    size_t wanted = frames * port->channels;
    size_t writable = free_samples - free_samples % port->channels;
    size_t count = wanted < writable ? wanted : writable;
    if (count != 0u) {
        bh_audio_mark(port, write_position, pts_ns);
    }
    if (pcm != NULL) {
        bh_pcm_ring_write(&port->ring, pcm, count);
    } else {
        static const float silence[512] = {0};
        for (size_t done = 0; done < count;) {
            size_t chunk = count - done < 512u ? count - done : 512u;
            bh_pcm_ring_write(&port->ring, silence, chunk);
            done += chunk;
        }
    }
    if (wanted > count) {
        atomic_fetch_add_explicit(&port->ring.dropped_samples, (uint64_t)(wanted - count), memory_order_relaxed);
    }
}

static HRESULT bh_audio_drain(BhAudioPort *port, BhAudioStream *stream) {
    for (;;) {
        UINT32 packet = 0;
        HRESULT result = IAudioCaptureClient_GetNextPacketSize(stream->capture, &packet);
        if (FAILED(result) || packet == 0u) {
            return result;
        }
        BYTE *data = NULL;
        UINT32 frames = 0;
        DWORD flags = 0;
        UINT64 counter_hns = 0;
        result = IAudioCaptureClient_GetBuffer(stream->capture, &data, &frames, &flags, NULL, &counter_hns);
        if (FAILED(result)) {
            return result;
        }
        bool silent = (flags & AUDCLNT_BUFFERFLAGS_SILENT) != 0u;
        uint64_t pts_ns = counter_hns != 0u ? (uint64_t)counter_hns * 100u : bh_now_ns();
        bh_audio_store(port, silent ? NULL : (const float *)data, frames, pts_ns);
        IAudioCaptureClient_ReleaseBuffer(stream->capture, frames);
    }
}

static size_t bh_audio_trim_backlog(BhAudioPort *port) {
    uint64_t read_position = atomic_load_explicit(&port->ring.read_pos, memory_order_relaxed);
    uint64_t write_position = atomic_load_explicit(&port->ring.write_pos, memory_order_acquire);
    size_t queued = (size_t)(write_position - read_position) / port->channels;
    if (queued > port->rate / BH_AUDIO_RENDER_BACKLOG_DIVISOR) {
        size_t excess = (queued - port->rate / BH_AUDIO_RENDER_KEPT_DIVISOR) * port->channels;
        atomic_store_explicit(&port->ring.read_pos, read_position + excess, memory_order_release);
        atomic_fetch_add_explicit(&port->ring.dropped_samples, (uint64_t)excess, memory_order_relaxed);
        queued -= excess / port->channels;
    }
    return queued;
}

static HRESULT bh_audio_render(BhAudioPort *port, BhAudioStream *stream) {
    UINT32 padding = 0u;
    HRESULT result = IAudioClient_GetCurrentPadding(stream->client, &padding);
    if (FAILED(result)) {
        return result;
    }
    size_t queued = bh_audio_trim_backlog(port);
    UINT32 wanted = port->rate / BH_AUDIO_RENDER_PADDING_DIVISOR;
    wanted = wanted < stream->buffer_frames ? wanted : stream->buffer_frames;
    if (padding >= wanted || queued == 0u) {
        return S_OK;
    }
    UINT32 frames = wanted - padding;
    frames = queued < frames ? (UINT32)queued : frames;
    BYTE *data = NULL;
    result = IAudioRenderClient_GetBuffer(stream->render, frames, &data);
    if (FAILED(result)) {
        return result;
    }
    bh_pcm_ring_read(&port->ring, (float *)data, (size_t)frames * port->channels);
    return IAudioRenderClient_ReleaseBuffer(stream->render, frames, 0);
}

static void bh_audio_release(BhAudioPort *port) {
    if (atomic_fetch_sub_explicit(&port->owners, 1, memory_order_acq_rel) != 1) {
        return;
    }
    if (port->stop != NULL) {
        CloseHandle(port->stop);
    }
    if (port->ready != NULL) {
        CloseHandle(port->ready);
    }
    if (port->data != NULL) {
        CloseHandle(port->data);
    }
    bh_pcm_ring_free(&port->ring);
    free(port);
}

static unsigned __stdcall bh_audio_worker(void *argument) {
    BhAudioPort *port = (BhAudioPort *)argument;
    CoInitializeEx(NULL, COINIT_MULTITHREADED);
    DWORD task_index = 0;
    HANDLE task = AvSetMmThreadCharacteristicsW(L"Pro Audio", &task_index);
    BhAudioStream stream = {0};
    port->open_result = bh_audio_stream_open(port, &stream);
    bool running = SUCCEEDED(port->open_result);
    if (!running) {
        bh_audio_stream_close(&stream);
    }
    SetEvent(port->ready);
    HANDLE events[2] = {port->stop, port->data};
    while (SUCCEEDED(port->open_result)) {
        DWORD woke = WaitForMultipleObjects(2, events, FALSE, running ? BH_AUDIO_POLL_MS : BH_AUDIO_RETRY_MS);
        if (woke == WAIT_OBJECT_0) {
            break;
        }
        if (woke == WAIT_FAILED) {
            bh_win_event(BH_EV_DEVICE_CHANGE, (uint32_t)HRESULT_FROM_WIN32(GetLastError()), port->handle, 0u);
            break;
        }
        if (!running) {
            running = SUCCEEDED(bh_audio_stream_open(port, &stream));
            if (!running) {
                bh_audio_stream_close(&stream);
            }
            continue;
        }
        HRESULT result = port->kind == BH_AUDIO_RENDER ? bh_audio_render(port, &stream) : bh_audio_drain(port, &stream);
        if (FAILED(result)) {
            bh_win_event(BH_EV_DEVICE_CHANGE, (uint32_t)result, port->handle, 0u);
            bh_audio_stream_close(&stream);
            running = false;
        }
    }
    bh_audio_stream_close(&stream);
    if (task != NULL) {
        AvRevertMmThreadCharacteristics(task);
    }
    CoUninitialize();
    bh_audio_release(port);
    return 0;
}

static void bh_audio_destroy(BhAudioPort *port) {
    if (port == NULL) {
        return;
    }
    if (port->thread != NULL) {
        SetEvent(port->stop);
        WaitForSingleObject(port->thread, BH_AUDIO_CLOSE_TIMEOUT_MS);
        CloseHandle(port->thread);
        port->thread = NULL;
    }
    bh_audio_release(port);
}

static size_t bh_audio_ring_samples(uint32_t channels) {
    size_t samples = BH_AUDIO_RING_MIN_SAMPLES;
    while (samples < (size_t)BH_AUDIO_RING_FRAMES * channels) {
        samples *= 2u;
    }
    return samples;
}

static BhAudioPort *bh_audio_create(uint32_t kind, uint32_t rate, uint32_t channels) {
    BhAudioPort *port = (BhAudioPort *)calloc(1, sizeof(BhAudioPort));
    if (port == NULL) {
        return NULL;
    }
    port->kind = kind;
    port->rate = rate;
    port->channels = channels;
    atomic_store_explicit(&port->owners, 1, memory_order_relaxed);
    InitializeSRWLock(&port->clock_lock);
    if (!bh_pcm_ring_init(&port->ring, bh_audio_ring_samples(channels))) {
        free(port);
        return NULL;
    }
    return port;
}

static bool bh_audio_process_exists(uint64_t process_id) {
    if (process_id == 0u || process_id > 0xffffffffull) {
        return false;
    }
    HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, (DWORD)process_id);
    if (process == NULL) {
        return GetLastError() == ERROR_ACCESS_DENIED;
    }
    CloseHandle(process);
    return true;
}

uint64_t bh_audio_open(const BhAudioDesc *desc, const uint8_t *device_uid, size_t uid_len) {
    if (desc == NULL || desc->channels > BH_AUDIO_MAX_CHANNELS || desc->kind < BH_AUDIO_CAPTURE ||
        desc->kind > BH_AUDIO_RENDER) {
        bh_common_set_error("invalid audio descriptor");
        return 0u;
    }
    if (desc->kind == BH_AUDIO_APP_TAP && !bh_audio_process_exists(desc->app)) {
        bh_common_set_error("application audio capture needs a running process id");
        return 0u;
    }
    bh_win_prepare();
    uint32_t rate = desc->rate == 0u && desc->kind == BH_AUDIO_APP_TAP ? BH_AUDIO_DEFAULT_RATE : desc->rate;
    BhAudioPort *port = bh_audio_create(desc->kind, rate, desc->channels != 0u ? desc->channels : 2u);
    if (port == NULL) {
        return 0u;
    }
    port->process_id = (DWORD)desc->app;
    bh_win_wide(device_uid, uid_len, port->device_id, BH_AUDIO_DEVICE_ID_CAP);
    port->stop = CreateEventW(NULL, TRUE, FALSE, NULL);
    port->ready = CreateEventW(NULL, TRUE, FALSE, NULL);
    port->data = CreateEventW(NULL, FALSE, FALSE, NULL);
    if (port->stop == NULL || port->ready == NULL || port->data == NULL) {
        bh_win_fail("audio events", HRESULT_FROM_WIN32(GetLastError()));
        bh_audio_destroy(port);
        return 0u;
    }
    uint64_t handle = bh_handle_add(BH_HANDLE_AUDIO, port);
    if (handle == 0u) {
        bh_audio_destroy(port);
        return 0u;
    }
    port->handle = handle;
    atomic_store_explicit(&port->owners, 2, memory_order_relaxed);
    port->thread = (HANDLE)_beginthreadex(NULL, 0, bh_audio_worker, port, 0, NULL);
    if (port->thread == NULL) {
        atomic_store_explicit(&port->owners, 1, memory_order_relaxed);
    }
    DWORD waited = port->thread != NULL ? WaitForSingleObject(port->ready, BH_AUDIO_OPEN_TIMEOUT_MS) : WAIT_FAILED;
    if (waited != WAIT_OBJECT_0 || FAILED(port->open_result)) {
        HRESULT result = waited == WAIT_OBJECT_0 ? port->open_result : HRESULT_FROM_WIN32(ERROR_TIMEOUT);
        bh_audio_close(handle);
        bh_win_fail("WASAPI open", FAILED(result) ? result : E_FAIL);
        return 0u;
    }
    return handle;
}

uint64_t bh_audio_open_passive(uint32_t rate, uint32_t channels) {
    if (rate == 0u || channels == 0u || channels > BH_AUDIO_MAX_CHANNELS) {
        return 0u;
    }
    BhAudioPort *port = bh_audio_create(BH_AUDIO_APP_TAP, rate, channels);
    if (port == NULL) {
        return 0u;
    }
    uint64_t handle = bh_handle_add(BH_HANDLE_AUDIO, port);
    if (handle == 0u) {
        bh_audio_destroy(port);
        return 0u;
    }
    port->handle = handle;
    return handle;
}

void bh_audio_feed_passive(uint64_t port_handle, const float *pcm, size_t frames, uint32_t channels, uint64_t pts_ns) {
    bh_media_lock_shared();
    BhAudioPort *port = (BhAudioPort *)bh_handle_get(port_handle, BH_HANDLE_AUDIO);
    if (port != NULL && port->thread == NULL && pcm != NULL) {
        if (channels == port->channels) {
            bh_audio_store(port, pcm, frames, pts_ns);
        } else {
            atomic_fetch_add_explicit(&port->ring.dropped_samples, (uint64_t)frames * port->channels, memory_order_relaxed);
        }
    }
    bh_media_unlock_shared();
}

uint64_t bh_audio_read(uint64_t port_handle, float *pcm, size_t cap_samples, BhAudioStamp *stamp) {
    if (stamp != NULL) {
        memset(stamp, 0, sizeof(*stamp));
    }
    bh_media_lock_shared();
    BhAudioPort *port = (BhAudioPort *)bh_handle_get(port_handle, BH_HANDLE_AUDIO);
    uint64_t taken = 0u;
    if (port != NULL && port->kind != BH_AUDIO_RENDER && pcm != NULL) {
        uint64_t read_position = atomic_load_explicit(&port->ring.read_pos, memory_order_relaxed);
        taken = bh_pcm_ring_read(&port->ring, pcm, cap_samples - cap_samples % port->channels);
        if (stamp != NULL && port->rate != 0u) {
            stamp->pts_ns = bh_audio_time_of(port, read_position);
            stamp->frames_total = (read_position + taken) / port->channels;
            stamp->rate = port->rate;
            stamp->dropped = (uint32_t)(atomic_load_explicit(&port->ring.dropped_samples, memory_order_relaxed) / port->channels);
        }
    }
    bh_media_unlock_shared();
    return taken;
}

uint64_t bh_audio_write(uint64_t port_handle, const float *pcm, size_t samples, uint64_t pts_ns) {
    (void)pts_ns;
    bh_media_lock_shared();
    BhAudioPort *port = (BhAudioPort *)bh_handle_get(port_handle, BH_HANDLE_AUDIO);
    size_t written = 0u;
    if (port != NULL && port->kind == BH_AUDIO_RENDER && pcm != NULL) {
        uint64_t write_position = atomic_load_explicit(&port->ring.write_pos, memory_order_relaxed);
        uint64_t read_position = atomic_load_explicit(&port->ring.read_pos, memory_order_acquire);
        size_t free_samples = port->ring.capacity_mask + 1u - (size_t)(write_position - read_position);
        size_t wanted = samples < free_samples ? samples : free_samples;
        written = bh_pcm_ring_write(&port->ring, pcm, wanted - wanted % port->channels);
        if (samples > written) {
            atomic_fetch_add_explicit(&port->ring.dropped_samples, (uint64_t)(samples - written), memory_order_relaxed);
        }
    } else {
        bh_common_set_error("not an audio render port");
    }
    bh_media_unlock_shared();
    return written;
}

uint32_t bh_audio_wait(uint64_t deadline_ns) {
    if (!bh_audio_wake_ready()) {
        bh_win_wait_until(deadline_ns);
        return 1u;
    }
    while (!atomic_exchange_explicit(&g_audio_wake_pending, false, memory_order_acq_rel) && bh_now_ns() < deadline_ns) {
        bh_win_wait_event_until(g_audio_wake, deadline_ns);
    }
    return 1u;
}

void bh_audio_wake(void) {
    if (bh_audio_wake_ready()) {
        atomic_store_explicit(&g_audio_wake_pending, true, memory_order_release);
        SetEvent(g_audio_wake);
    }
}

void bh_audio_close(uint64_t port_handle) {
    bh_media_lock_exclusive();
    BhAudioPort *port = (BhAudioPort *)bh_handle_take(port_handle, BH_HANDLE_AUDIO);
    bh_media_unlock_exclusive();
    bh_audio_destroy(port);
}

void bh_audio_close_all(void) {
    for (;;) {
        bh_media_lock_exclusive();
        BhAudioPort *port = (BhAudioPort *)bh_handle_take_any(BH_HANDLE_AUDIO, NULL);
        bh_media_unlock_exclusive();
        if (port == NULL) {
            break;
        }
        bh_audio_destroy(port);
    }
    if (bh_audio_wake_ready()) {
        atomic_store_explicit(&g_audio_wake_pending, false, memory_order_release);
        ResetEvent(g_audio_wake);
    }
}
