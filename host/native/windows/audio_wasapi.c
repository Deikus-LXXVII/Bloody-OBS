#include <initguid.h>
#include <mmdeviceapi.h>
#include <audioclient.h>
#include <avrt.h>
#include <functiondiscoverykeys_devpkey.h>
#include <ksmedia.h>
#include <process.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include "win_internal.h"

#define BH_AUDIO_RING_SAMPLES (1u << 19)
#define BH_AUDIO_BUFFER_HNS 2000000
#define BH_AUDIO_POLL_MS 10u
#define BH_AUDIO_RETRY_MS 500u
#define BH_AUDIO_OPEN_TIMEOUT_MS 5000u
#define BH_AUDIO_MAX_CHANNELS 8u
#define BH_AUDIO_DEVICE_ID_CAP 256
#define BH_DEVICE_FLAG_DEFAULT 1u

DEFINE_GUID(bh_clsid_device_enumerator, 0xbcde0395, 0xe52f, 0x467c, 0x8e, 0x3d, 0xc4, 0x57, 0x92, 0x91, 0x69, 0x2e);
DEFINE_GUID(bh_iid_device_enumerator, 0xa95664d2, 0x9614, 0x4f35, 0xa7, 0x46, 0xde, 0x8d, 0xb6, 0x36, 0x17, 0xe6);
DEFINE_GUID(bh_iid_audio_client, 0x1cb9ad4c, 0xdbfa, 0x4c32, 0xb1, 0x78, 0xc2, 0xf5, 0x68, 0xa7, 0x03, 0xb2);
DEFINE_GUID(bh_iid_capture_client, 0xc8adbd64, 0xe71e, 0x48a0, 0xa4, 0xde, 0x18, 0x5c, 0x39, 0x5c, 0xd3, 0x17);
DEFINE_GUID(bh_subtype_float, 0x00000003, 0x0000, 0x0010, 0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71);

typedef struct BhAudioStream {
    IAudioClient *client;
    IAudioCaptureClient *capture;
} BhAudioStream;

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
    SRWLOCK clock_lock;
    uint64_t anchor_position;
    uint64_t anchor_pts_ns;
    _Atomic uint64_t frames_total;
    uint64_t handle;
} BhAudioPort;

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
    BH_RELEASE(stream->client);
}

static HRESULT bh_audio_stream_open(BhAudioPort *port, BhAudioStream *stream) {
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
    result = IMMDevice_Activate(device, &bh_iid_audio_client, CLSCTX_ALL, NULL, (void **)&stream->client);
    IMMDevice_Release(device);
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
    if (port->kind == BH_AUDIO_LOOPBACK) {
        flags |= AUDCLNT_STREAMFLAGS_LOOPBACK;
    }
    result = IAudioClient_Initialize(stream->client, AUDCLNT_SHAREMODE_SHARED, flags, BH_AUDIO_BUFFER_HNS, 0, &format.Format, NULL);
    if (SUCCEEDED(result)) {
        result = IAudioClient_SetEventHandle(stream->client, port->data);
    }
    if (SUCCEEDED(result)) {
        result = IAudioClient_GetService(stream->client, &bh_iid_capture_client, (void **)&stream->capture);
    }
    if (SUCCEEDED(result)) {
        result = IAudioClient_Start(stream->client);
    }
    return result;
}

static void bh_audio_store(BhAudioPort *port, const float *pcm, size_t frames, uint64_t pts_ns) {
    uint64_t write_position = atomic_load_explicit(&port->ring.write_pos, memory_order_relaxed);
    uint64_t read_position = atomic_load_explicit(&port->ring.read_pos, memory_order_acquire);
    size_t free_samples = port->ring.capacity_mask + 1u - (size_t)(write_position - read_position);
    size_t wanted = frames * port->channels;
    size_t writable = free_samples - free_samples % port->channels;
    size_t count = wanted < writable ? wanted : writable;
    AcquireSRWLockExclusive(&port->clock_lock);
    port->anchor_position = write_position;
    port->anchor_pts_ns = pts_ns;
    ReleaseSRWLockExclusive(&port->clock_lock);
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
    atomic_fetch_add_explicit(&port->frames_total, (uint64_t)frames, memory_order_relaxed);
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
        bh_audio_store(port, silent ? NULL : (const float *)data, frames, (uint64_t)counter_hns * 100u);
        IAudioCaptureClient_ReleaseBuffer(stream->capture, frames);
    }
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
        if (!running) {
            running = SUCCEEDED(bh_audio_stream_open(port, &stream));
            if (!running) {
                bh_audio_stream_close(&stream);
            }
            continue;
        }
        HRESULT result = bh_audio_drain(port, &stream);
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
    return 0;
}

static void bh_audio_destroy(BhAudioPort *port) {
    if (port == NULL) {
        return;
    }
    if (port->thread != NULL) {
        SetEvent(port->stop);
        WaitForSingleObject(port->thread, INFINITE);
        CloseHandle(port->thread);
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

static BhAudioPort *bh_audio_create(uint32_t kind, uint32_t rate, uint32_t channels) {
    BhAudioPort *port = (BhAudioPort *)calloc(1, sizeof(BhAudioPort));
    if (port == NULL) {
        return NULL;
    }
    port->kind = kind;
    port->rate = rate;
    port->channels = channels;
    InitializeSRWLock(&port->clock_lock);
    if (!bh_pcm_ring_init(&port->ring, BH_AUDIO_RING_SAMPLES)) {
        free(port);
        return NULL;
    }
    return port;
}

uint64_t bh_audio_open(const BhAudioDesc *desc, const uint8_t *device_uid, size_t uid_len) {
    if (desc == NULL || desc->channels > BH_AUDIO_MAX_CHANNELS) {
        bh_common_set_error("invalid audio descriptor");
        return 0u;
    }
    if (desc->kind != BH_AUDIO_CAPTURE && desc->kind != BH_AUDIO_LOOPBACK) {
        bh_common_set_error("only audio capture and loopback are implemented on windows yet");
        return 0u;
    }
    bh_win_prepare();
    BhAudioPort *port = bh_audio_create(desc->kind, desc->rate, desc->channels != 0u ? desc->channels : 2u);
    if (port == NULL) {
        return 0u;
    }
    bh_win_wide(device_uid, uid_len, port->device_id, BH_AUDIO_DEVICE_ID_CAP);
    port->stop = CreateEventW(NULL, TRUE, FALSE, NULL);
    port->ready = CreateEventW(NULL, TRUE, FALSE, NULL);
    port->data = CreateEventW(NULL, FALSE, FALSE, NULL);
    uint64_t handle = bh_handle_add(BH_HANDLE_AUDIO, port);
    if (handle == 0u) {
        bh_audio_destroy(port);
        return 0u;
    }
    port->handle = handle;
    port->thread = (HANDLE)_beginthreadex(NULL, 0, bh_audio_worker, port, 0, NULL);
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

void bh_audio_feed_passive(uint64_t port_handle, const float *pcm, size_t frames, uint64_t pts_ns) {
    bh_media_lock_shared();
    BhAudioPort *port = (BhAudioPort *)bh_handle_get(port_handle, BH_HANDLE_AUDIO);
    if (port != NULL && port->thread == NULL && pcm != NULL) {
        bh_audio_store(port, pcm, frames, pts_ns);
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
    if (port != NULL && pcm != NULL) {
        uint64_t read_position = atomic_load_explicit(&port->ring.read_pos, memory_order_relaxed);
        taken = bh_pcm_ring_read(&port->ring, pcm, cap_samples - cap_samples % port->channels);
        if (stamp != NULL && port->rate != 0u) {
            AcquireSRWLockShared(&port->clock_lock);
            int64_t offset_frames = ((int64_t)read_position - (int64_t)port->anchor_position) / (int64_t)port->channels;
            uint64_t anchor = port->anchor_pts_ns;
            ReleaseSRWLockShared(&port->clock_lock);
            stamp->pts_ns = (uint64_t)((int64_t)anchor + offset_frames * 1000000000ll / (int64_t)port->rate);
            stamp->frames_total = atomic_load_explicit(&port->frames_total, memory_order_relaxed);
            stamp->rate = port->rate;
            stamp->dropped = (uint32_t)(atomic_load_explicit(&port->ring.dropped_samples, memory_order_relaxed) / port->channels);
        }
    }
    bh_media_unlock_shared();
    return taken;
}

uint64_t bh_audio_write(uint64_t port, const float *pcm, size_t samples, uint64_t pts_ns) {
    (void)port;
    (void)pcm;
    (void)samples;
    (void)pts_ns;
    bh_common_set_error("audio monitoring output is not implemented on windows yet");
    return 0u;
}

uint32_t bh_audio_wait(uint64_t deadline_ns) {
    bh_win_wait_until(deadline_ns);
    return 1u;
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
            return;
        }
        bh_audio_destroy(port);
    }
}
