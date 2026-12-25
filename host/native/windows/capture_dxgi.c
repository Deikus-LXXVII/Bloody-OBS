#include <stdlib.h>
#include <string.h>
#include "win_internal.h"

#define BH_CAPTURE_RETRY_NS 500000000ull
#define BH_DEVICE_FLAG_PRIMARY 1u

typedef struct BhCapture {
    IDXGIOutput1 *output;
    IDXGIOutputDuplication *duplication;
    bool active;
    uint64_t retry_at_ns;
    uint64_t texture;
    uint32_t width;
    uint32_t height;
    DXGI_FORMAT format;
    uint32_t rotation;
    uint64_t sequence;
    uint32_t reported_state;
    uint32_t slot;
    uint64_t handle;
} BhCapture;

typedef struct BhSource {
    uint32_t slot;
    BhCapture *capture;
    void *web_view;
} BhSource;

static uint8_t g_slot_used[BH_MAX_SOURCES];
static SRWLOCK g_slot_lock = SRWLOCK_INIT;
static BhCapture *g_captures[BH_MAX_SOURCES];
static SRWLOCK g_capture_lock = SRWLOCK_INIT;

uint32_t bh_source_slot_reserve(void) {
    uint32_t reserved = BH_MAX_SOURCES;
    AcquireSRWLockExclusive(&g_slot_lock);
    for (uint32_t i = 0; i < BH_MAX_SOURCES; ++i) {
        if (g_slot_used[i] == 0u) {
            g_slot_used[i] = 1u;
            reserved = i;
            break;
        }
    }
    ReleaseSRWLockExclusive(&g_slot_lock);
    return reserved;
}

void bh_source_slot_release(uint32_t slot) {
    if (slot >= BH_MAX_SOURCES) {
        return;
    }
    bh_common_mailbox_clear(slot);
    AcquireSRWLockExclusive(&g_slot_lock);
    g_slot_used[slot] = 0u;
    ReleaseSRWLockExclusive(&g_slot_lock);
}

void bh_capture_enum_displays(BhDevice *out, size_t cap, uint64_t *count) {
    IDXGIFactory1 *factory = NULL;
    if (FAILED(CreateDXGIFactory1(&IID_IDXGIFactory1, (void **)&factory))) {
        return;
    }
    IDXGIAdapter1 *adapter = NULL;
    for (UINT a = 0; IDXGIFactory1_EnumAdapters1(factory, a, &adapter) == S_OK; ++a) {
        IDXGIOutput *output = NULL;
        for (UINT o = 0; IDXGIAdapter1_EnumOutputs(adapter, o, &output) == S_OK; ++o) {
            DXGI_OUTPUT_DESC desc;
            if (SUCCEEDED(IDXGIOutput_GetDesc(output, &desc)) && desc.AttachedToDesktop) {
                if (out != NULL && *count < cap) {
                    BhDevice *device = &out[*count];
                    memset(device, 0, sizeof(*device));
                    device->id = ((uint64_t)(a + 1u) << 32) | o;
                    device->kind = BH_SRC_DISPLAY;
                    device->flags = desc.DesktopCoordinates.left == 0 && desc.DesktopCoordinates.top == 0 ? BH_DEVICE_FLAG_PRIMARY : 0u;
                    device->w = (uint32_t)(desc.DesktopCoordinates.right - desc.DesktopCoordinates.left);
                    device->h = (uint32_t)(desc.DesktopCoordinates.bottom - desc.DesktopCoordinates.top);
                    DISPLAY_DEVICEW monitor = {0};
                    monitor.cb = sizeof(monitor);
                    bool named = EnumDisplayDevicesW(desc.DeviceName, 0, &monitor, 0) != FALSE;
                    bh_win_utf8(named ? monitor.DeviceString : desc.DeviceName, device->name, sizeof(device->name));
                    bh_win_utf8(desc.DeviceName, device->uid, sizeof(device->uid));
                }
                *count += 1u;
            }
            IDXGIOutput_Release(output);
            output = NULL;
        }
        IDXGIAdapter1_Release(adapter);
        adapter = NULL;
    }
    IDXGIFactory1_Release(factory);
}

static bool bh_capture_adapter_index(IDXGIAdapter *adapter, uint32_t *index_out) {
    DXGI_ADAPTER_DESC wanted;
    IDXGIFactory1 *factory = NULL;
    if (FAILED(IDXGIAdapter_GetDesc(adapter, &wanted)) ||
        FAILED(CreateDXGIFactory1(&IID_IDXGIFactory1, (void **)&factory))) {
        return false;
    }
    bool found = false;
    IDXGIAdapter1 *candidate = NULL;
    for (UINT i = 0; !found && IDXGIFactory1_EnumAdapters1(factory, i, &candidate) == S_OK; ++i) {
        DXGI_ADAPTER_DESC1 desc;
        if (SUCCEEDED(IDXGIAdapter1_GetDesc1(candidate, &desc)) && desc.AdapterLuid.LowPart == wanted.AdapterLuid.LowPart &&
            desc.AdapterLuid.HighPart == wanted.AdapterLuid.HighPart) {
            *index_out = i;
            found = true;
        }
        IDXGIAdapter1_Release(candidate);
        candidate = NULL;
    }
    IDXGIFactory1_Release(factory);
    return found;
}

static IDXGIOutput1 *bh_capture_find_output(uint64_t device_id) {
    IDXGIDevice *dxgi_device = NULL;
    IDXGIAdapter *adapter = NULL;
    if (FAILED(ID3D11Device_QueryInterface(bh_gfx_device(), &IID_IDXGIDevice, (void **)&dxgi_device))) {
        return NULL;
    }
    HRESULT result = IDXGIDevice_GetAdapter(dxgi_device, &adapter);
    IDXGIDevice_Release(dxgi_device);
    if (FAILED(result)) {
        return NULL;
    }
    if (device_id != 0u) {
        uint32_t wanted_adapter = (uint32_t)(device_id >> 32) - 1u;
        uint32_t device_adapter = 0u;
        if (!bh_capture_adapter_index(adapter, &device_adapter) || wanted_adapter != device_adapter) {
            IDXGIAdapter_Release(adapter);
            return NULL;
        }
    }
    IDXGIOutput1 *chosen = NULL;
    IDXGIOutput *output = NULL;
    for (UINT i = 0; chosen == NULL && IDXGIAdapter_EnumOutputs(adapter, i, &output) == S_OK; ++i) {
        DXGI_OUTPUT_DESC desc;
        bool wanted = SUCCEEDED(IDXGIOutput_GetDesc(output, &desc)) && desc.AttachedToDesktop &&
                      (device_id == 0u || (device_id & 0xffffffffu) == i);
        if (wanted) {
            IDXGIOutput_QueryInterface(output, &IID_IDXGIOutput1, (void **)&chosen);
        }
        IDXGIOutput_Release(output);
        output = NULL;
    }
    IDXGIAdapter_Release(adapter);
    return chosen;
}

static void bh_capture_report(BhCapture *capture, uint32_t state, HRESULT result) {
    if (capture->reported_state != state) {
        capture->reported_state = state;
        bh_win_event(BH_EV_SOURCE_STATE, state, capture->handle, (uint64_t)(uint32_t)result);
    }
}

static bool bh_capture_match_texture(BhCapture *capture, const D3D11_TEXTURE2D_DESC *desc) {
    if (capture->texture != 0u && capture->width == desc->Width && capture->height == desc->Height &&
        capture->format == desc->Format) {
        return true;
    }
    bh_common_mailbox_clear(capture->slot);
    bh_gfx_release(capture->texture);
    capture->texture = bh_gfx_add_texture(BH_GFX_TEXTURE, desc->Width, desc->Height, desc->Format, NULL, BH_TEXTURE_OPAQUE);
    capture->width = desc->Width;
    capture->height = desc->Height;
    capture->format = desc->Format;
    return capture->texture != 0u;
}

static void bh_capture_publish(BhCapture *capture, IDXGIResource *resource, uint64_t pts_ns) {
    ID3D11Texture2D *frame = NULL;
    if (FAILED(IDXGIResource_QueryInterface(resource, &IID_ID3D11Texture2D, (void **)&frame))) {
        return;
    }
    D3D11_TEXTURE2D_DESC desc;
    ID3D11Texture2D_GetDesc(frame, &desc);
    if (bh_capture_match_texture(capture, &desc)) {
        bh_gfx_lock();
        ID3D11Texture2D *copy = bh_gfx_texture_of(capture->texture);
        if (copy != NULL) {
            ID3D11DeviceContext_CopyResource(bh_gfx_context(), (ID3D11Resource *)copy, (ID3D11Resource *)frame);
        }
        bh_gfx_unlock();
        if (copy != NULL) {
            BhSourceFrame published = {0};
            published.source = capture->handle;
            published.texture = capture->texture;
            published.pts_ns = pts_ns;
            published.seq = ++capture->sequence;
            published.width = desc.Width;
            published.height = desc.Height;
            published.format = BH_IMAGE_FORMAT_BGRA8;
            published.rotation = capture->rotation;
            bh_common_mailbox_publish(capture->slot, &published);
        }
    }
    ID3D11Texture2D_Release(frame);
}

static void bh_capture_start_duplication(BhCapture *capture) {
    HRESULT result = IDXGIOutput1_DuplicateOutput(capture->output, (IUnknown *)bh_gfx_device(), &capture->duplication);
    if (FAILED(result)) {
        capture->duplication = NULL;
        capture->retry_at_ns = bh_now_ns() + BH_CAPTURE_RETRY_NS;
        bh_capture_report(capture, BH_SOURCE_STATE_UNAVAILABLE, result);
        return;
    }
    DXGI_OUTDUPL_DESC desc;
    IDXGIOutputDuplication_GetDesc(capture->duplication, &desc);
    capture->rotation = desc.Rotation > DXGI_MODE_ROTATION_IDENTITY ? (uint32_t)(desc.Rotation - DXGI_MODE_ROTATION_IDENTITY) * 90u : 0u;
    bh_capture_report(capture, BH_SOURCE_STATE_ACTIVE, S_OK);
}

static void bh_capture_poll(BhCapture *capture) {
    if (!capture->active) {
        return;
    }
    if (capture->duplication == NULL) {
        if (bh_now_ns() < capture->retry_at_ns) {
            return;
        }
        bh_capture_start_duplication(capture);
        if (capture->duplication == NULL) {
            return;
        }
    }
    DXGI_OUTDUPL_FRAME_INFO info = {0};
    IDXGIResource *resource = NULL;
    HRESULT result = IDXGIOutputDuplication_AcquireNextFrame(capture->duplication, 0, &info, &resource);
    if (result == DXGI_ERROR_WAIT_TIMEOUT) {
        return;
    }
    if (FAILED(result)) {
        bh_capture_report(capture, BH_SOURCE_STATE_UNAVAILABLE, result);
        BH_RELEASE(capture->duplication);
        capture->retry_at_ns = result == DXGI_ERROR_ACCESS_LOST ? 0u : bh_now_ns() + BH_CAPTURE_RETRY_NS;
        return;
    }
    if (info.LastPresentTime.QuadPart != 0) {
        bh_capture_publish(capture, resource, bh_win_qpc_to_ns((uint64_t)info.LastPresentTime.QuadPart));
    } else if (capture->texture == 0u) {
        bh_capture_publish(capture, resource, bh_now_ns());
    }
    BH_RELEASE(resource);
    IDXGIOutputDuplication_ReleaseFrame(capture->duplication);
}

static void bh_capture_destroy(BhCapture *capture) {
    if (capture == NULL) {
        return;
    }
    AcquireSRWLockExclusive(&g_capture_lock);
    if (capture->slot < BH_MAX_SOURCES && g_captures[capture->slot] == capture) {
        g_captures[capture->slot] = NULL;
    }
    ReleaseSRWLockExclusive(&g_capture_lock);
    BH_RELEASE(capture->duplication);
    BH_RELEASE(capture->output);
    bh_gfx_release(capture->texture);
    free(capture);
}

static void bh_source_destroy(BhSource *source) {
    if (source->web_view != NULL) {
        bh_web_view_close(source->web_view);
    }
    bh_capture_destroy(source->capture);
    bh_source_slot_release(source->slot);
    free(source);
}

uint64_t bh_source_add_web(void *view, uint32_t *slot_out) {
    BhSource *source = (BhSource *)calloc(1, sizeof(BhSource));
    if (source == NULL) {
        return 0u;
    }
    source->slot = bh_source_slot_reserve();
    if (source->slot >= BH_MAX_SOURCES) {
        bh_common_set_error("all source slots are in use");
        free(source);
        return 0u;
    }
    source->web_view = view;
    uint64_t handle = bh_handle_add(BH_HANDLE_SOURCE, source);
    if (handle == 0u) {
        bh_source_slot_release(source->slot);
        free(source);
        return 0u;
    }
    *slot_out = source->slot;
    return handle;
}

uint64_t bh_source_open(const BhSourceDesc *desc, const uint8_t *config, size_t config_len) {
    (void)config;
    (void)config_len;
    if (desc == NULL || desc->kind != BH_SRC_DISPLAY) {
        bh_common_set_error("only display sources are implemented on windows yet");
        return 0u;
    }
    if (!bh_gfx_ensure_device()) {
        return 0u;
    }
    BhSource *source = (BhSource *)calloc(1, sizeof(BhSource));
    BhCapture *capture = (BhCapture *)calloc(1, sizeof(BhCapture));
    if (source == NULL || capture == NULL) {
        free(source);
        free(capture);
        return 0u;
    }
    source->capture = capture;
    source->slot = bh_source_slot_reserve();
    capture->slot = source->slot;
    capture->output = bh_capture_find_output(desc->device);
    if (source->slot >= BH_MAX_SOURCES || capture->output == NULL) {
        bh_common_set_error(capture->output == NULL ? "no desktop output on the compositing GPU" : "all source slots are in use");
        bh_source_destroy(source);
        return 0u;
    }
    uint64_t handle = bh_handle_add(BH_HANDLE_SOURCE, source);
    if (handle == 0u) {
        bh_source_destroy(source);
        return 0u;
    }
    capture->handle = handle;
    capture->active = true;
    AcquireSRWLockExclusive(&g_capture_lock);
    g_captures[capture->slot] = capture;
    ReleaseSRWLockExclusive(&g_capture_lock);
    return handle;
}

uint32_t bh_source_update(uint64_t source, const uint8_t *config, size_t config_len) {
    (void)config;
    (void)config_len;
    return bh_handle_get(source, BH_HANDLE_SOURCE) != NULL ? 1u : 0u;
}

uint32_t bh_source_active(uint64_t source_handle, uint32_t active) {
    BhSource *source = (BhSource *)bh_handle_get(source_handle, BH_HANDLE_SOURCE);
    if (source == NULL) {
        return 0u;
    }
    if (source->capture != NULL) {
        AcquireSRWLockExclusive(&g_capture_lock);
        source->capture->active = active != 0u;
        if (!source->capture->active) {
            BH_RELEASE(source->capture->duplication);
        }
        ReleaseSRWLockExclusive(&g_capture_lock);
    }
    return 1u;
}

void bh_source_close(uint64_t source_handle) {
    BhSource *source = (BhSource *)bh_handle_take(source_handle, BH_HANDLE_SOURCE);
    if (source != NULL) {
        bh_source_destroy(source);
    }
}

void bh_sources_close_all(void) {
    BhSource *source = NULL;
    while ((source = (BhSource *)bh_handle_take_any(BH_HANDLE_SOURCE, NULL)) != NULL) {
        bh_source_destroy(source);
    }
}

uint64_t bh_sources_latch(BhSourceFrame *frames, size_t cap) {
    AcquireSRWLockExclusive(&g_capture_lock);
    for (uint32_t i = 0; i < BH_MAX_SOURCES; ++i) {
        if (g_captures[i] != NULL) {
            bh_capture_poll(g_captures[i]);
        }
    }
    ReleaseSRWLockExclusive(&g_capture_lock);
    bh_web_tick_all(bh_now_ns());
    return bh_common_mailbox_latch_all(frames, cap);
}
