#include <stdlib.h>
#include <string.h>
#include "win_internal.h"
#include <mferror.h>
#include <mfreadwrite.h>

#pragma comment(lib, "gdi32.lib")
#pragma comment(lib, "mfreadwrite.lib")

#define BH_CAPTURE_RETRY_NS 500000000ull
#define BH_DEVICE_FLAG_PRIMARY 1u
#define BH_FEED_DEFAULT_PERIOD_NS 33000000ull
#define BH_CAMERA_LINK_CAP 512
#define BH_WINDOW_CLASS_CAP 257
#define BH_IDENTITY_PART_CAP 1024
#define BH_PRINT_WINDOW_FULL_CONTENT 0x00000002u
#define BH_DWM_EXTENDED_FRAME_BOUNDS 9u
#define BH_DWM_CLOAKED 14u

typedef HRESULT(WINAPI *BhDwmGetWindowAttribute)(HWND window, DWORD attribute, PVOID value, DWORD size);

typedef struct BhFeed {
    BhPublisher publisher;
    BhWorker worker;
    _Atomic uint32_t active;
    uint64_t period_ns;
    uint32_t wanted_width;
    uint32_t wanted_height;
    HWND window;
    bool show_cursor;
    wchar_t camera_link[BH_CAMERA_LINK_CAP];
} BhFeed;

typedef struct BhCapture {
    IDXGIOutput1 *output;
    IDXGIOutputDuplication *duplication;
    BhWgc composed;
    BhWgcRetry composed_retry;
    HMONITOR monitor;
    bool show_cursor;
    bool cursor_unsupported;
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
                    DISPLAY_DEVICEW iface = {0};
                    iface.cb = sizeof(iface);
                    bool has_iface = EnumDisplayDevicesW(desc.DeviceName, 0, &iface, EDD_GET_DEVICE_INTERFACE_NAME) != FALSE &&
                                     iface.DeviceID[0] != L'\0';
                    bh_win_utf8(named ? monitor.DeviceString : desc.DeviceName, device->name, sizeof(device->name));
                    bh_win_utf8(has_iface ? iface.DeviceID : desc.DeviceName, device->uid, sizeof(device->uid));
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
    ID3D11Device *device = bh_gfx_retain_device();
    if (device == NULL) {
        return NULL;
    }
    HRESULT queried = ID3D11Device_QueryInterface(device, &IID_IDXGIDevice, (void **)&dxgi_device);
    ID3D11Device_Release(device);
    if (FAILED(queried)) {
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

static void bh_capture_publish(BhCapture *capture, ID3D11Texture2D *frame, uint32_t max_width, uint32_t max_height, uint64_t pts_ns) {
    D3D11_TEXTURE2D_DESC desc;
    ID3D11Texture2D_GetDesc(frame, &desc);
    desc.Width = max_width < desc.Width ? max_width : desc.Width;
    desc.Height = max_height < desc.Height ? max_height : desc.Height;
    if (bh_capture_match_texture(capture, &desc)) {
        bh_gfx_lock();
        ID3D11Texture2D *copy = bh_gfx_context() != NULL ? bh_gfx_texture_of(capture->texture) : NULL;
        if (copy != NULL) {
            D3D11_BOX box = {0, 0, 0, desc.Width, desc.Height, 1};
            ID3D11DeviceContext_CopySubresourceRegion(bh_gfx_context(), (ID3D11Resource *)copy, 0, 0, 0, 0,
                                                      (ID3D11Resource *)frame, 0, &box);
            ID3D11DeviceContext_Flush(bh_gfx_context());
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
}

static void bh_capture_publish_resource(BhCapture *capture, IDXGIResource *resource, uint64_t pts_ns) {
    ID3D11Texture2D *frame = NULL;
    if (SUCCEEDED(IDXGIResource_QueryInterface(resource, &IID_ID3D11Texture2D, (void **)&frame))) {
        bh_capture_publish(capture, frame, D3D11_REQ_TEXTURE2D_U_OR_V_DIMENSION, D3D11_REQ_TEXTURE2D_U_OR_V_DIMENSION, pts_ns);
        ID3D11Texture2D_Release(frame);
    }
}

static bool bh_capture_settle_composed(BhCapture *capture, HRESULT result) {
    if (bh_wgc_settle(&capture->composed, &capture->composed_retry, result)) {
        return true;
    }
    capture->cursor_unsupported = bh_wgc_unsupported(result);
    if (!capture->cursor_unsupported) {
        BH_RELEASE(capture->duplication);
        bh_capture_report(capture, BH_SOURCE_STATE_UNAVAILABLE, result);
    }
    return false;
}

static bool bh_capture_start_composed(BhCapture *capture) {
    if (!bh_wgc_retry_due(&capture->composed_retry)) {
        return false;
    }
    DXGI_OUTPUT_DESC desc;
    HRESULT result = IDXGIOutput1_GetDesc(capture->output, &desc);
    if (SUCCEEDED(result)) {
        capture->monitor = desc.Monitor;
        result = bh_wgc_item_for_monitor(desc.Monitor, &capture->composed.item);
    }
    if (SUCCEEDED(result)) {
        ID3D11Device *device = bh_gfx_retain_device();
        result = device != NULL ? bh_wgc_start(&capture->composed, device, true) : DXGI_ERROR_DEVICE_REMOVED;
        BH_RELEASE(device);
    }
    if (!bh_capture_settle_composed(capture, result)) {
        return false;
    }
    BH_RELEASE(capture->duplication);
    capture->rotation = 0u;
    bh_capture_report(capture, BH_SOURCE_STATE_ACTIVE, S_OK);
    return true;
}

static bool bh_capture_composing(BhCapture *capture) {
    if (!capture->show_cursor) {
        return false;
    }
    if (capture->composed.session == NULL) {
        return bh_capture_start_composed(capture);
    }
    MONITORINFO info = {0};
    info.cbSize = sizeof(info);
    HRESULT attached = GetMonitorInfoW(capture->monitor, &info) ? S_OK : DXGI_ERROR_ACCESS_LOST;
    return bh_capture_settle_composed(capture, attached);
}

static void bh_capture_drain_composed(BhCapture *capture) {
    void *frame = bh_wgc_latest_frame(&capture->composed);
    if (frame == NULL) {
        return;
    }
    ID3D11Texture2D *source = NULL;
    BhSizeInt32 content = {0, 0};
    if (SUCCEEDED(bh_wgc_frame_texture(frame, &source, &content)) && content.width > 0 && content.height > 0) {
        bh_capture_publish(capture, source, (uint32_t)content.width, (uint32_t)content.height, bh_now_ns());
    }
    BH_RELEASE(source);
    bh_wgc_close_frame(&frame);
    if (bh_wgc_resized(&capture->composed, content)) {
        bh_wgc_stop(&capture->composed);
    }
}

static void bh_capture_start_duplication(BhCapture *capture) {
    ID3D11Device *device = bh_gfx_retain_device();
    HRESULT result = device != NULL ? IDXGIOutput1_DuplicateOutput(capture->output, (IUnknown *)device, &capture->duplication)
                                    : E_NOINTERFACE;
    BH_RELEASE(device);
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
    if (bh_capture_composing(capture)) {
        bh_capture_drain_composed(capture);
        return;
    }
    if (capture->show_cursor && !capture->cursor_unsupported) {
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
        bh_capture_publish_resource(capture, resource, bh_win_qpc_to_ns((uint64_t)info.LastPresentTime.QuadPart));
    } else if (capture->texture == 0u) {
        bh_capture_publish_resource(capture, resource, bh_now_ns());
    }
    BH_RELEASE(resource);
    IDXGIOutputDuplication_ReleaseFrame(capture->duplication);
}

static void bh_capture_destroy(void *impl) {
    BhCapture *capture = (BhCapture *)impl;
    bh_wgc_stop(&capture->composed);
    BH_RELEASE(capture->duplication);
    BH_RELEASE(capture->output);
    bh_gfx_release(capture->texture);
    free(capture);
}

static void *bh_capture_open(const BhSourceDesc *desc, const uint8_t *config, size_t config_len, uint32_t slot, uint64_t handle) {
    (void)config;
    (void)config_len;
    BhCapture *capture = (BhCapture *)calloc(1, sizeof(BhCapture));
    if (capture == NULL) {
        return NULL;
    }
    capture->slot = slot;
    capture->handle = handle;
    capture->active = true;
    capture->show_cursor = (desc->flags & BH_SOURCE_FLAG_CURSOR) != 0u;
    capture->output = bh_capture_find_output(desc->device);
    if (capture->output == NULL) {
        bh_common_set_error("no desktop output on the compositing GPU");
        free(capture);
        return NULL;
    }
    return capture;
}

static void bh_capture_set_active(void *impl, bool active) {
    BhCapture *capture = (BhCapture *)impl;
    capture->active = active;
    capture->composed_retry = (BhWgcRetry){0};
    if (!active) {
        bh_wgc_stop(&capture->composed);
        BH_RELEASE(capture->duplication);
    }
}

static void bh_capture_poll_source(void *impl) {
    bh_capture_poll((BhCapture *)impl);
}

const BhSourceProvider bh_display_provider = {bh_capture_open, bh_capture_destroy, NULL, bh_capture_set_active, bh_capture_poll_source,
                                               NULL};

static BOOL CALLBACK bh_dwm_resolve(PINIT_ONCE once, PVOID parameter, PVOID *context) {
    (void)once;
    (void)parameter;
    HMODULE module = LoadLibraryExW(L"dwmapi.dll", NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
    *context = module != NULL ? (PVOID)GetProcAddress(module, "DwmGetWindowAttribute") : NULL;
    return TRUE;
}

static bool bh_dwm_attribute(HWND window, DWORD attribute, void *value, DWORD size) {
    static INIT_ONCE once = INIT_ONCE_STATIC_INIT;
    PVOID resolved = NULL;
    InitOnceExecuteOnce(&once, bh_dwm_resolve, NULL, &resolved);
    return resolved != NULL && SUCCEEDED(((BhDwmGetWindowAttribute)resolved)(window, attribute, value, size));
}

bool bh_dwm_cloaked(HWND window) {
    DWORD cloaked = 0u;
    return bh_dwm_attribute(window, BH_DWM_CLOAKED, &cloaked, sizeof(cloaked)) && cloaked != 0u;
}

typedef struct BhWindowList {
    BhDevice *out;
    size_t cap;
    uint64_t *count;
} BhWindowList;

static size_t bh_utf8_clip(const uint8_t *text, size_t length, size_t limit) {
    if (length <= limit) {
        return length;
    }
    while (limit > 0u && (text[limit] & 0xc0u) == 0x80u) {
        limit -= 1u;
    }
    return limit;
}

static void bh_window_identity(HWND window, uint8_t *out, size_t cap) {
    wchar_t class_wide[BH_WINDOW_CLASS_CAP] = {0};
    GetClassNameW(window, class_wide, BH_WINDOW_CLASS_CAP);
    uint8_t class_name[BH_IDENTITY_PART_CAP] = {0};
    bh_win_utf8(class_wide, class_name, sizeof(class_name));
    uint8_t executable[BH_IDENTITY_PART_CAP] = {0};
    DWORD process = 0u;
    GetWindowThreadProcessId(window, &process);
    bh_process_executable(process, executable, sizeof(executable));
    size_t class_length = strlen((const char *)class_name);
    size_t executable_length = strlen((const char *)executable);
    if (cap == 0u) {
        return;
    }
    memset(out, 0, cap);
    if (class_length == 0u) {
        memcpy(out, executable, bh_utf8_clip(executable, executable_length, cap - 1u));
        return;
    }
    bool names_executable = executable_length != 0u && executable_length + 2u < cap;
    class_length = bh_utf8_clip(class_name, class_length, names_executable ? cap - executable_length - 2u : cap - 1u);
    memcpy(out, class_name, class_length);
    if (names_executable) {
        out[class_length] = ':';
        memcpy(out + class_length + 1u, executable, executable_length);
    }
}

static BOOL CALLBACK bh_capture_list_window(HWND window, LPARAM parameter) {
    BhWindowList *list = (BhWindowList *)parameter;
    wchar_t title[256];
    RECT rect;
    if (!IsWindowVisible(window) || GetWindowTextW(window, title, 256) == 0 || !GetWindowRect(window, &rect) ||
        rect.right <= rect.left || rect.bottom <= rect.top || bh_dwm_cloaked(window)) {
        return TRUE;
    }
    if (list->out != NULL && *list->count < list->cap) {
        BhDevice *device = &list->out[*list->count];
        memset(device, 0, sizeof(*device));
        device->id = (uint64_t)(uintptr_t)window;
        device->kind = BH_SRC_WINDOW;
        device->flags = IsIconic(window) ? 0u : 1u;
        device->w = (uint32_t)(rect.right - rect.left);
        device->h = (uint32_t)(rect.bottom - rect.top);
        bh_win_utf8(title, device->name, sizeof(device->name));
        bh_window_identity(window, device->uid, sizeof(device->uid));
    }
    *list->count += 1u;
    return TRUE;
}

void bh_capture_enum_windows(BhDevice *out, size_t cap, uint64_t *count) {
    BhWindowList list = {out, cap, count};
    EnumWindows(bh_capture_list_window, (LPARAM)&list);
}

static uint32_t bh_camera_list(IMFActivate ***activates_out) {
    *activates_out = NULL;
    if (!bh_media_foundation_start()) {
        return 0u;
    }
    IMFAttributes *attributes = NULL;
    UINT32 count = 0u;
    if (SUCCEEDED(MFCreateAttributes(&attributes, 1))) {
        IMFAttributes_SetGUID(attributes, &MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE, &MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_GUID);
        if (FAILED(MFEnumDeviceSources(attributes, activates_out, &count))) {
            count = 0u;
        }
        IMFAttributes_Release(attributes);
    }
    return count;
}

static uint64_t bh_camera_id(const wchar_t *link) {
    uint64_t hash = 14695981039346656037ull;
    for (; *link != L'\0'; ++link) {
        hash = (hash ^ (uint64_t)*link) * 1099511628211ull;
    }
    return hash != 0u ? hash : 1u;
}

static bool bh_camera_link(IMFActivate *activate, wchar_t *link) {
    return SUCCEEDED(IMFActivate_GetString(activate, &MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_SYMBOLIC_LINK, link,
                                           BH_CAMERA_LINK_CAP, NULL));
}

void bh_capture_enum_cameras(BhDevice *out, size_t cap, uint64_t *count) {
    IMFActivate **activates = NULL;
    uint32_t total = bh_camera_list(&activates);
    for (uint32_t i = 0; i < total; ++i) {
        wchar_t link[BH_CAMERA_LINK_CAP];
        if (bh_camera_link(activates[i], link)) {
            if (out != NULL && *count < cap) {
                BhDevice *device = &out[*count];
                memset(device, 0, sizeof(*device));
                device->id = bh_camera_id(link);
                device->kind = BH_SRC_CAMERA;
                wchar_t name[256] = {0};
                IMFActivate_GetString(activates[i], &MF_DEVSOURCE_ATTRIBUTE_FRIENDLY_NAME, name, 256, NULL);
                bh_win_utf8(name, device->name, sizeof(device->name));
                bh_win_utf8(link, device->uid, sizeof(device->uid));
            }
            *count += 1u;
        }
        IMFActivate_Release(activates[i]);
    }
    CoTaskMemFree(activates);
}

static bool bh_camera_find(uint64_t device_id, wchar_t *link_out) {
    IMFActivate **activates = NULL;
    uint32_t total = bh_camera_list(&activates);
    bool found = false;
    for (uint32_t i = 0; i < total; ++i) {
        wchar_t link[BH_CAMERA_LINK_CAP];
        if (!found && bh_camera_link(activates[i], link) && (device_id == 0u || bh_camera_id(link) == device_id)) {
            lstrcpynW(link_out, link, BH_CAMERA_LINK_CAP);
            found = true;
        }
        IMFActivate_Release(activates[i]);
    }
    CoTaskMemFree(activates);
    return found;
}

static void bh_window_surface_init(BhWindowSurface *surface) {
    memset(surface, 0, sizeof(*surface));
    surface->context = CreateCompatibleDC(NULL);
}

static void bh_window_surface_release(BhWindowSurface *surface) {
    if (surface->bitmap != NULL) {
        SelectObject(surface->context, surface->original);
        DeleteObject(surface->bitmap);
        surface->bitmap = NULL;
    }
    free(surface->previous);
    surface->previous = NULL;
    surface->width = 0u;
    surface->height = 0u;
    surface->published = false;
}

static void bh_window_surface_destroy(BhWindowSurface *surface) {
    bh_window_surface_release(surface);
    if (surface->context != NULL) {
        DeleteDC(surface->context);
        surface->context = NULL;
    }
}

static bool bh_window_surface_resize(BhWindowSurface *surface, uint32_t width, uint32_t height) {
    if (surface->context == NULL) {
        return false;
    }
    if (surface->bitmap != NULL && surface->width == width && surface->height == height) {
        return true;
    }
    bh_window_surface_release(surface);
    BITMAPINFO info = {0};
    info.bmiHeader.biSize = sizeof(info.bmiHeader);
    info.bmiHeader.biWidth = (LONG)width;
    info.bmiHeader.biHeight = -(LONG)height;
    info.bmiHeader.biPlanes = 1;
    info.bmiHeader.biBitCount = 32;
    info.bmiHeader.biCompression = BI_RGB;
    void *bits = NULL;
    surface->bitmap = CreateDIBSection(surface->context, &info, DIB_RGB_COLORS, &bits, NULL, 0);
    surface->previous = (uint32_t *)calloc((size_t)width * height, sizeof(uint32_t));
    if (surface->bitmap == NULL || surface->previous == NULL) {
        bh_window_surface_release(surface);
        return false;
    }
    surface->original = SelectObject(surface->context, surface->bitmap);
    surface->pixels = (uint32_t *)bits;
    surface->width = width;
    surface->height = height;
    return true;
}

static void bh_window_print(BhPublisher *publisher, HWND window, BhWindowSurface *surface) {
    RECT bounds;
    if (IsIconic(window) || IsHungAppWindow(window) || !GetWindowRect(window, &bounds)) {
        return;
    }
    LONG width = bounds.right - bounds.left;
    LONG height = bounds.bottom - bounds.top;
    if (width <= 0 || height <= 0 || width > D3D11_REQ_TEXTURE2D_U_OR_V_DIMENSION ||
        height > D3D11_REQ_TEXTURE2D_U_OR_V_DIMENSION || !bh_window_surface_resize(surface, (uint32_t)width, (uint32_t)height)) {
        return;
    }
    if (!PrintWindow(window, surface->context, BH_PRINT_WINDOW_FULL_CONTENT)) {
        bh_publisher_report(publisher, BH_SOURCE_STATE_UNAVAILABLE, HRESULT_FROM_WIN32(GetLastError()), 0u);
        return;
    }
    GdiFlush();
    size_t count = (size_t)width * (size_t)height;
    for (size_t i = 0; i < count; ++i) {
        surface->pixels[i] |= 0xff000000u;
    }
    if (surface->published && memcmp(surface->pixels, surface->previous, count * sizeof(uint32_t)) == 0) {
        return;
    }
    memcpy(surface->previous, surface->pixels, count * sizeof(uint32_t));
    RECT visible = bounds;
    RECT frame;
    if (bh_dwm_attribute(window, BH_DWM_EXTENDED_FRAME_BOUNDS, &frame, sizeof(frame)) && frame.left >= bounds.left &&
        frame.top >= bounds.top && frame.right <= bounds.right && frame.bottom <= bounds.bottom && frame.right > frame.left &&
        frame.bottom > frame.top) {
        visible = frame;
    }
    const uint32_t *start = surface->pixels + (size_t)(visible.top - bounds.top) * (size_t)width + (visible.left - bounds.left);
    surface->published = bh_publisher_pixels(publisher, (const uint8_t *)start, (uint32_t)width * 4u,
                                             (uint32_t)(visible.right - visible.left), (uint32_t)(visible.bottom - visible.top));
    if (surface->published) {
        bh_publisher_report(publisher, BH_SOURCE_STATE_ACTIVE, S_OK, 0u);
    }
}

static bool bh_feed_wait(BhFeed *feed, uint64_t pause_ns) {
    return bh_worker_wait(&feed->worker, atomic_load_explicit(&feed->active, memory_order_acquire) != 0u ? pause_ns : UINT64_MAX);
}

static void bh_window_grab_copy(const BhWindowGrab *grab, BhPublisher *publisher, ID3D11Texture2D *source, BhSizeInt32 content) {
    if (content.width <= 0 || content.height <= 0 || IsIconic(grab->window)) {
        return;
    }
    D3D11_TEXTURE2D_DESC desc;
    ID3D11Texture2D_GetDesc(source, &desc);
    uint32_t width = (uint32_t)content.width < desc.Width ? (uint32_t)content.width : desc.Width;
    uint32_t height = (uint32_t)content.height < desc.Height ? (uint32_t)content.height : desc.Height;
    ID3D11Texture2D *target = bh_publisher_begin(publisher, width, height);
    if (target != NULL) {
        D3D11_BOX box = {0, 0, 0, width, height, 1};
        ID3D11DeviceContext_CopySubresourceRegion(bh_gfx_context(), (ID3D11Resource *)target, 0, 0, 0, 0,
                                                  (ID3D11Resource *)source, 0, &box);
        bh_publisher_end(publisher, true, bh_now_ns(), 0u);
        bh_publisher_report(publisher, BH_SOURCE_STATE_ACTIVE, S_OK, 0u);
    }
}

static void bh_window_grab_drain(BhWindowGrab *grab, BhPublisher *publisher) {
    void *frame = bh_wgc_latest_frame(&grab->capture);
    if (frame == NULL) {
        return;
    }
    ID3D11Texture2D *source = NULL;
    BhSizeInt32 content = {0, 0};
    if (SUCCEEDED(bh_wgc_frame_texture(frame, &source, &content))) {
        bh_window_grab_copy(grab, publisher, source, content);
    }
    BH_RELEASE(source);
    bh_wgc_close_frame(&frame);
    if (bh_wgc_resized(&grab->capture, content)) {
        bh_wgc_stop(&grab->capture);
    }
}

static bool bh_window_grab_start(BhWindowGrab *grab) {
    if (!bh_wgc_retry_due(&grab->retry)) {
        return false;
    }
    HRESULT result = bh_wgc_item_for_window(grab->window, &grab->capture.item);
    if (SUCCEEDED(result)) {
        ID3D11Device *device = bh_gfx_retain_device();
        result = device != NULL ? bh_wgc_start(&grab->capture, device, grab->show_cursor) : E_NOINTERFACE;
        BH_RELEASE(device);
    }
    if (!bh_wgc_settle(&grab->capture, &grab->retry, result)) {
        return false;
    }
    bh_window_surface_release(&grab->surface);
    return true;
}

void bh_window_grab_init(BhWindowGrab *grab, HWND window, bool show_cursor) {
    memset(grab, 0, sizeof(*grab));
    grab->window = window;
    grab->show_cursor = show_cursor;
    bh_window_surface_init(&grab->surface);
}

void bh_window_grab_poll(BhWindowGrab *grab, BhPublisher *publisher) {
    if (grab->capture.session != NULL || bh_window_grab_start(grab)) {
        bh_window_grab_drain(grab, publisher);
    } else {
        bh_window_print(publisher, grab->window, &grab->surface);
    }
}

void bh_window_grab_stop(BhWindowGrab *grab) {
    bh_wgc_stop(&grab->capture);
    bh_window_surface_release(&grab->surface);
    grab->retry = (BhWgcRetry){0};
}

void bh_window_grab_destroy(BhWindowGrab *grab) {
    bh_window_grab_stop(grab);
    bh_window_surface_destroy(&grab->surface);
}

static uint64_t bh_window_feed_tick(BhFeed *feed, BhWindowGrab *grab) {
    if (!IsWindow(grab->window)) {
        bh_window_grab_stop(grab);
        bh_publisher_blank(&feed->publisher);
        bh_publisher_report(&feed->publisher, BH_SOURCE_STATE_UNAVAILABLE, HRESULT_FROM_WIN32(ERROR_INVALID_WINDOW_HANDLE), 0u);
        return UINT64_MAX;
    }
    if (IsIconic(grab->window)) {
        bh_window_grab_stop(grab);
    } else {
        bh_window_grab_poll(grab, &feed->publisher);
    }
    return feed->period_ns;
}

static void bh_window_feed_run(void *owner) {
    BhFeed *feed = (BhFeed *)owner;
    CoInitializeEx(NULL, COINIT_MULTITHREADED);
    SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    BhWindowGrab grab;
    bh_window_grab_init(&grab, feed->window, feed->show_cursor);
    uint64_t pause_ns = 0u;
    while (bh_worker_wait(&feed->worker, pause_ns)) {
        if (atomic_load_explicit(&feed->active, memory_order_acquire) != 0u) {
            pause_ns = bh_window_feed_tick(feed, &grab);
        } else {
            bh_window_grab_stop(&grab);
            pause_ns = UINT64_MAX;
        }
    }
    bh_window_grab_destroy(&grab);
    CoUninitialize();
}

typedef struct BhCameraSession {
    IMFMediaSource *source;
    IMFSourceReader *reader;
    uint32_t width;
    uint32_t height;
    LONG stride;
    uint8_t *pixels;
} BhCameraSession;

static void bh_camera_close(BhCameraSession *session) {
    BH_RELEASE(session->reader);
    if (session->source != NULL) {
        IMFMediaSource_Shutdown(session->source);
    }
    BH_RELEASE(session->source);
    free(session->pixels);
    memset(session, 0, sizeof(*session));
}

static HRESULT bh_camera_refresh_format(BhCameraSession *session) {
    IMFMediaType *type = NULL;
    HRESULT result = IMFSourceReader_GetCurrentMediaType(session->reader, (DWORD)MF_SOURCE_READER_FIRST_VIDEO_STREAM, &type);
    if (FAILED(result)) {
        return result;
    }
    UINT64 size = 0u;
    result = IMFMediaType_GetUINT64(type, &MF_MT_FRAME_SIZE, &size);
    UINT32 stride = 0u;
    if (FAILED(IMFMediaType_GetUINT32(type, &MF_MT_DEFAULT_STRIDE, &stride))) {
        stride = (uint32_t)(size >> 32) * 4u;
    }
    IMFMediaType_Release(type);
    uint32_t width = (uint32_t)(size >> 32);
    uint32_t height = (uint32_t)size;
    if (FAILED(result) || width == 0u || height == 0u || width > D3D11_REQ_TEXTURE2D_U_OR_V_DIMENSION ||
        height > D3D11_REQ_TEXTURE2D_U_OR_V_DIMENSION) {
        return MF_E_INVALIDMEDIATYPE;
    }
    free(session->pixels);
    session->pixels = (uint8_t *)malloc((size_t)width * height * 4u);
    session->width = width;
    session->height = height;
    session->stride = (LONG)stride;
    return session->pixels != NULL ? S_OK : E_OUTOFMEMORY;
}

static HRESULT bh_camera_request_rgb(IMFSourceReader *reader, uint32_t width, uint32_t height) {
    IMFMediaType *type = NULL;
    HRESULT result = MFCreateMediaType(&type);
    if (FAILED(result)) {
        return result;
    }
    IMFMediaType_SetGUID(type, &MF_MT_MAJOR_TYPE, &MFMediaType_Video);
    IMFMediaType_SetGUID(type, &MF_MT_SUBTYPE, &MFVideoFormat_RGB32);
    if (width != 0u && height != 0u) {
        IMFMediaType_SetUINT64(type, &MF_MT_FRAME_SIZE, ((UINT64)width << 32) | height);
    }
    result = IMFSourceReader_SetCurrentMediaType(reader, (DWORD)MF_SOURCE_READER_FIRST_VIDEO_STREAM, NULL, type);
    IMFMediaType_Release(type);
    return result;
}

static HRESULT bh_camera_read_from(BhCameraSession *session, uint32_t width, uint32_t height) {
    IMFAttributes *attributes = NULL;
    HRESULT result = MFCreateAttributes(&attributes, 1);
    if (SUCCEEDED(result)) {
        IMFAttributes_SetUINT32(attributes, &MF_SOURCE_READER_ENABLE_VIDEO_PROCESSING, TRUE);
        result = MFCreateSourceReaderFromMediaSource(session->source, attributes, &session->reader);
    }
    BH_RELEASE(attributes);
    if (SUCCEEDED(result)) {
        result = bh_camera_request_rgb(session->reader, width, height);
        if (FAILED(result)) {
            result = bh_camera_request_rgb(session->reader, 0u, 0u);
        }
    }
    if (SUCCEEDED(result)) {
        result = bh_camera_refresh_format(session);
    }
    return result;
}

static HRESULT bh_camera_attach(const BhFeed *feed, BhCameraSession *session) {
    IMFAttributes *attributes = NULL;
    HRESULT result = MFCreateAttributes(&attributes, 2);
    if (SUCCEEDED(result)) {
        IMFAttributes_SetGUID(attributes, &MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE, &MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_GUID);
        IMFAttributes_SetString(attributes, &MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_SYMBOLIC_LINK, feed->camera_link);
        result = MFCreateDeviceSource(attributes, &session->source);
    }
    BH_RELEASE(attributes);
    if (SUCCEEDED(result)) {
        result = bh_camera_read_from(session, feed->wanted_width, feed->wanted_height);
    }
    return result;
}

static uint64_t bh_camera_pitch_bytes(LONG pitch) {
    return pitch < 0 ? (uint64_t)(-(int64_t)pitch) : (uint64_t)pitch;
}

static HRESULT bh_camera_copy(BhCameraSession *session, IMFSample *sample) {
    IMFMediaBuffer *buffer = NULL;
    HRESULT result = IMFSample_ConvertToContiguousBuffer(sample, &buffer);
    if (FAILED(result)) {
        return result;
    }
    IMF2DBuffer *planar = NULL;
    BYTE *top = NULL;
    LONG pitch = 0;
    DWORD length = 0u;
    if (SUCCEEDED(IMFMediaBuffer_QueryInterface(buffer, &IID_IMF2DBuffer, (void **)&planar))) {
        result = IMF2DBuffer_Lock2D(planar, &top, &pitch);
    } else {
        BYTE *data = NULL;
        result = IMFMediaBuffer_Lock(buffer, &data, NULL, &length);
        pitch = session->stride;
        uint64_t magnitude = bh_camera_pitch_bytes(pitch);
        if (SUCCEEDED(result) && magnitude * session->height > length) {
            IMFMediaBuffer_Unlock(buffer);
            result = MF_E_BUFFERTOOSMALL;
        }
        if (SUCCEEDED(result)) {
            top = pitch < 0 ? data + (size_t)magnitude * (session->height - 1u) : data;
        }
    }
    if (SUCCEEDED(result)) {
        bool wide_enough = bh_camera_pitch_bytes(pitch) >= (uint64_t)session->width * 4u;
        for (uint32_t row = 0; wide_enough && row < session->height; ++row) {
            const uint32_t *from = (const uint32_t *)(top + (ptrdiff_t)pitch * (ptrdiff_t)row);
            uint32_t *to = (uint32_t *)(session->pixels + (size_t)row * session->width * 4u);
            for (uint32_t column = 0; column < session->width; ++column) {
                to[column] = from[column] | 0xff000000u;
            }
        }
        if (planar != NULL) {
            IMF2DBuffer_Unlock2D(planar);
        } else {
            IMFMediaBuffer_Unlock(buffer);
        }
        result = wide_enough ? S_OK : MF_E_BUFFERTOOSMALL;
    }
    BH_RELEASE(planar);
    IMFMediaBuffer_Release(buffer);
    return result;
}

static HRESULT bh_camera_pull(BhFeed *feed, BhCameraSession *session) {
    DWORD flags = 0u;
    LONGLONG timestamp = 0;
    IMFSample *sample = NULL;
    HRESULT result = IMFSourceReader_ReadSample(session->reader, (DWORD)MF_SOURCE_READER_FIRST_VIDEO_STREAM, 0, NULL, &flags,
                                                &timestamp, &sample);
    if (SUCCEEDED(result) && (flags & (MF_SOURCE_READERF_ERROR | MF_SOURCE_READERF_ENDOFSTREAM)) != 0u) {
        result = MF_E_END_OF_STREAM;
    }
    if (SUCCEEDED(result) && (flags & MF_SOURCE_READERF_CURRENTMEDIATYPECHANGED) != 0u) {
        result = bh_camera_refresh_format(session);
    }
    if (SUCCEEDED(result) && sample != NULL) {
        result = bh_camera_copy(session, sample);
        if (SUCCEEDED(result) &&
            bh_publisher_pixels(&feed->publisher, session->pixels, session->width * 4u, session->width, session->height)) {
            bh_publisher_report(&feed->publisher, BH_SOURCE_STATE_ACTIVE, S_OK, 0u);
        }
    }
    BH_RELEASE(sample);
    return result;
}

static void bh_camera_feed_run(void *owner) {
    BhFeed *feed = (BhFeed *)owner;
    CoInitializeEx(NULL, COINIT_MULTITHREADED);
    BhCameraSession session = {0};
    uint64_t pause_ns = 0u;
    while (bh_feed_wait(feed, pause_ns)) {
        pause_ns = 0u;
        if (atomic_load_explicit(&feed->active, memory_order_acquire) == 0u) {
            bh_camera_close(&session);
            bh_publisher_blank(&feed->publisher);
            continue;
        }
        HRESULT result = session.reader != NULL ? bh_camera_pull(feed, &session) : bh_camera_attach(feed, &session);
        if (FAILED(result)) {
            bh_camera_close(&session);
            bh_publisher_report(&feed->publisher, BH_SOURCE_STATE_UNAVAILABLE, result, 0u);
            pause_ns = BH_CAPTURE_RETRY_NS;
        }
    }
    bh_camera_close(&session);
    CoUninitialize();
}

static void bh_feed_dispose(void *owner) {
    free(owner);
}

static void bh_feed_stop(void *impl) {
    BhFeed *feed = (BhFeed *)impl;
    bh_publisher_retire(&feed->publisher);
    bh_worker_stop(&feed->worker);
}

static void bh_feed_destroy(void *impl) {
    BhFeed *feed = (BhFeed *)impl;
    bh_feed_stop(feed);
    bh_worker_close(&feed->worker);
}

static void bh_feed_set_active(void *impl, bool active) {
    BhFeed *feed = (BhFeed *)impl;
    atomic_store_explicit(&feed->active, active ? 1u : 0u, memory_order_release);
    bh_worker_wake(&feed->worker);
}

static BhFeed *bh_feed_create(const BhSourceDesc *desc, uint32_t slot, uint64_t handle, void (*run)(void *)) {
    BhFeed *feed = (BhFeed *)calloc(1, sizeof(BhFeed));
    if (feed == NULL || !bh_worker_init(&feed->worker, feed, run, bh_feed_dispose)) {
        free(feed);
        bh_common_set_error("source could not be created");
        return NULL;
    }
    bh_publisher_init(&feed->publisher, slot, handle, BH_TEXTURE_OPAQUE);
    atomic_store_explicit(&feed->active, 1u, memory_order_relaxed);
    feed->period_ns = desc->fps_num != 0u && desc->fps_den != 0u ? 1000000000ull * desc->fps_den / desc->fps_num
                                                                  : BH_FEED_DEFAULT_PERIOD_NS;
    feed->period_ns = feed->period_ns != 0u ? feed->period_ns : BH_FEED_DEFAULT_PERIOD_NS;
    feed->wanted_width = desc->w;
    feed->wanted_height = desc->h;
    return feed;
}

static void *bh_feed_start(BhFeed *feed) {
    if (!bh_worker_start(&feed->worker)) {
        bh_feed_destroy(feed);
        bh_common_set_error("capture thread could not start");
        return NULL;
    }
    return feed;
}

static void *bh_window_open(const BhSourceDesc *desc, const uint8_t *config, size_t config_len, uint32_t slot, uint64_t handle) {
    (void)config;
    (void)config_len;
    if (desc->device == 0u || !IsWindow((HWND)(uintptr_t)desc->device)) {
        bh_common_set_error("window was not found");
        return NULL;
    }
    BhFeed *feed = bh_feed_create(desc, slot, handle, bh_window_feed_run);
    if (feed == NULL) {
        return NULL;
    }
    feed->window = (HWND)(uintptr_t)desc->device;
    feed->show_cursor = (desc->flags & BH_SOURCE_FLAG_CURSOR) != 0u;
    return bh_feed_start(feed);
}

static void *bh_camera_open(const BhSourceDesc *desc, const uint8_t *config, size_t config_len, uint32_t slot, uint64_t handle) {
    (void)config;
    (void)config_len;
    BhFeed *feed = bh_feed_create(desc, slot, handle, bh_camera_feed_run);
    if (feed == NULL) {
        return NULL;
    }
    if (!bh_camera_find(desc->device, feed->camera_link)) {
        bh_common_set_error("camera was not found");
        bh_feed_destroy(feed);
        return NULL;
    }
    return bh_feed_start(feed);
}

const BhSourceProvider bh_window_provider = {bh_window_open, bh_feed_destroy, NULL, bh_feed_set_active, NULL, bh_feed_stop};
const BhSourceProvider bh_camera_provider = {bh_camera_open, bh_feed_destroy, NULL, bh_feed_set_active, NULL, bh_feed_stop};
