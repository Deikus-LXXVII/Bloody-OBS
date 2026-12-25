#include <process.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include "win_internal.h"
#include <mferror.h>
#include <mfreadwrite.h>

#pragma comment(lib, "gdi32.lib")
#pragma comment(lib, "mfreadwrite.lib")

#define BH_CAPTURE_RETRY_NS 500000000ull
#define BH_DEVICE_FLAG_PRIMARY 1u
#define BH_FEED_CLOSE_TIMEOUT_MS 500u
#define BH_FEED_DEFAULT_PERIOD_MS 33u
#define BH_CAMERA_LINK_CAP 512
#define BH_PRINT_WINDOW_FULL_CONTENT 0x00000002u
#define BH_DWM_EXTENDED_FRAME_BOUNDS 9u
#define BH_DWM_CLOAKED 14u

typedef HRESULT(WINAPI *BhDwmGetWindowAttribute)(HWND window, DWORD attribute, PVOID value, DWORD size);

typedef struct BhFeed {
    uint32_t kind;
    _Atomic long owners;
    HANDLE thread;
    HANDLE stop;
    HANDLE wake;
    _Atomic uint32_t active;
    SRWLOCK publish_lock;
    bool retired;
    uint32_t slot;
    uint64_t handle;
    uint64_t texture;
    uint32_t width;
    uint32_t height;
    uint64_t sequence;
    uint32_t reported_state;
    DWORD period_ms;
    uint32_t wanted_width;
    uint32_t wanted_height;
    HWND window;
    wchar_t camera_link[BH_CAMERA_LINK_CAP];
} BhFeed;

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
    BhFeed *feed;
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

static void bh_feed_destroy(struct BhFeed *feed);

static void bh_source_destroy(BhSource *source) {
    if (source->web_view != NULL) {
        bh_web_view_close(source->web_view);
    }
    bh_feed_destroy(source->feed);
    bh_capture_destroy(source->capture);
    bh_source_slot_release(source->slot);
    free(source);
}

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

typedef struct BhWindowList {
    BhDevice *out;
    size_t cap;
    uint64_t *count;
} BhWindowList;

static BOOL CALLBACK bh_capture_list_window(HWND window, LPARAM parameter) {
    BhWindowList *list = (BhWindowList *)parameter;
    wchar_t title[256];
    RECT rect;
    DWORD cloaked = 0u;
    if (!IsWindowVisible(window) || GetWindowTextW(window, title, 256) == 0 || !GetWindowRect(window, &rect) ||
        rect.right <= rect.left || rect.bottom <= rect.top ||
        (bh_dwm_attribute(window, BH_DWM_CLOAKED, &cloaked, sizeof(cloaked)) && cloaked != 0u)) {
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
        wchar_t class_name[128] = {0};
        GetClassNameW(window, class_name, 128);
        bh_win_utf8(class_name, device->uid, sizeof(device->uid));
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

static void bh_feed_release(BhFeed *feed) {
    if (atomic_fetch_sub_explicit(&feed->owners, 1, memory_order_acq_rel) != 1) {
        return;
    }
    if (feed->stop != NULL) {
        CloseHandle(feed->stop);
    }
    if (feed->wake != NULL) {
        CloseHandle(feed->wake);
    }
    free(feed);
}

static void bh_feed_report(BhFeed *feed, uint32_t state, HRESULT result) {
    if (feed->reported_state != state) {
        feed->reported_state = state;
        bh_win_event(BH_EV_SOURCE_STATE, state, feed->handle, (uint64_t)(uint32_t)result);
    }
}

static void bh_feed_blank(BhFeed *feed) {
    AcquireSRWLockExclusive(&feed->publish_lock);
    if (!feed->retired) {
        bh_common_mailbox_clear(feed->slot);
    }
    ReleaseSRWLockExclusive(&feed->publish_lock);
}

static bool bh_feed_publish(BhFeed *feed, const uint8_t *pixels, uint32_t row_bytes, uint32_t width, uint32_t height) {
    bool delivered = false;
    AcquireSRWLockExclusive(&feed->publish_lock);
    if (!feed->retired) {
        if (feed->texture == 0u || feed->width != width || feed->height != height) {
            bh_common_mailbox_clear(feed->slot);
            bh_gfx_release(feed->texture);
            feed->texture = bh_gfx_add_texture(BH_GFX_TEXTURE, width, height, DXGI_FORMAT_B8G8R8A8_UNORM, NULL, BH_TEXTURE_OPAQUE);
            feed->width = width;
            feed->height = height;
        }
        bh_gfx_lock();
        ID3D11Texture2D *texture = bh_gfx_texture_of(feed->texture);
        if (texture != NULL) {
            ID3D11DeviceContext_UpdateSubresource(bh_gfx_context(), (ID3D11Resource *)texture, 0, NULL, pixels, row_bytes, 0);
        }
        bh_gfx_unlock();
        if (texture != NULL) {
            BhSourceFrame published = {0};
            published.source = feed->handle;
            published.texture = feed->texture;
            published.pts_ns = bh_now_ns();
            published.seq = ++feed->sequence;
            published.width = width;
            published.height = height;
            published.format = BH_IMAGE_FORMAT_BGRA8;
            bh_common_mailbox_publish(feed->slot, &published);
            delivered = true;
        }
    }
    ReleaseSRWLockExclusive(&feed->publish_lock);
    return delivered;
}

static bool bh_feed_wait(BhFeed *feed, DWORD milliseconds) {
    HANDLE events[2] = {feed->stop, feed->wake};
    DWORD wait_ms = atomic_load_explicit(&feed->active, memory_order_acquire) != 0u ? milliseconds : INFINITE;
    return WaitForMultipleObjects(2, events, FALSE, wait_ms) != WAIT_OBJECT_0;
}

typedef struct BhWindowSurface {
    HDC context;
    HBITMAP bitmap;
    HGDIOBJ original;
    uint32_t *pixels;
    uint32_t *previous;
    uint32_t width;
    uint32_t height;
    bool published;
} BhWindowSurface;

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

static bool bh_window_surface_resize(BhWindowSurface *surface, uint32_t width, uint32_t height) {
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

static void bh_window_capture(BhFeed *feed, BhWindowSurface *surface) {
    if (!IsWindow(feed->window)) {
        if (surface->published) {
            bh_feed_blank(feed);
            surface->published = false;
        }
        bh_feed_report(feed, BH_SOURCE_STATE_UNAVAILABLE, HRESULT_FROM_WIN32(ERROR_INVALID_WINDOW_HANDLE));
        return;
    }
    RECT bounds;
    if (IsIconic(feed->window) || IsHungAppWindow(feed->window) || !GetWindowRect(feed->window, &bounds)) {
        return;
    }
    LONG width = bounds.right - bounds.left;
    LONG height = bounds.bottom - bounds.top;
    if (width <= 0 || height <= 0 || width > D3D11_REQ_TEXTURE2D_U_OR_V_DIMENSION ||
        height > D3D11_REQ_TEXTURE2D_U_OR_V_DIMENSION || !bh_window_surface_resize(surface, (uint32_t)width, (uint32_t)height)) {
        return;
    }
    if (!PrintWindow(feed->window, surface->context, BH_PRINT_WINDOW_FULL_CONTENT)) {
        bh_feed_report(feed, BH_SOURCE_STATE_UNAVAILABLE, HRESULT_FROM_WIN32(GetLastError()));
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
    if (bh_dwm_attribute(feed->window, BH_DWM_EXTENDED_FRAME_BOUNDS, &frame, sizeof(frame)) && frame.left >= bounds.left &&
        frame.top >= bounds.top && frame.right <= bounds.right && frame.bottom <= bounds.bottom && frame.right > frame.left &&
        frame.bottom > frame.top) {
        visible = frame;
    }
    const uint32_t *start = surface->pixels + (size_t)(visible.top - bounds.top) * (size_t)width + (visible.left - bounds.left);
    surface->published = bh_feed_publish(feed, (const uint8_t *)start, (uint32_t)width * 4u,
                                         (uint32_t)(visible.right - visible.left), (uint32_t)(visible.bottom - visible.top));
    if (surface->published) {
        bh_feed_report(feed, BH_SOURCE_STATE_ACTIVE, S_OK);
    }
}

static unsigned __stdcall bh_window_feed_thread(void *argument) {
    BhFeed *feed = (BhFeed *)argument;
    SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    BhWindowSurface surface = {0};
    surface.context = CreateCompatibleDC(NULL);
    while (surface.context != NULL && bh_feed_wait(feed, feed->period_ms)) {
        if (atomic_load_explicit(&feed->active, memory_order_acquire) != 0u) {
            bh_window_capture(feed, &surface);
        } else {
            surface.published = false;
        }
    }
    bh_window_surface_release(&surface);
    if (surface.context != NULL) {
        DeleteDC(surface.context);
    }
    bh_feed_release(feed);
    return 0u;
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

static HRESULT bh_camera_open(const BhFeed *feed, BhCameraSession *session) {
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
            bh_feed_publish(feed, session->pixels, session->width * 4u, session->width, session->height)) {
            bh_feed_report(feed, BH_SOURCE_STATE_ACTIVE, S_OK);
        }
    }
    BH_RELEASE(sample);
    return result;
}

static unsigned __stdcall bh_camera_feed_thread(void *argument) {
    BhFeed *feed = (BhFeed *)argument;
    CoInitializeEx(NULL, COINIT_MULTITHREADED);
    BhCameraSession session = {0};
    DWORD pause_ms = 0u;
    while (bh_feed_wait(feed, pause_ms)) {
        pause_ms = 0u;
        if (atomic_load_explicit(&feed->active, memory_order_acquire) == 0u) {
            bh_camera_close(&session);
            bh_feed_blank(feed);
            continue;
        }
        HRESULT result = session.reader != NULL ? bh_camera_pull(feed, &session) : bh_camera_open(feed, &session);
        if (FAILED(result)) {
            bh_camera_close(&session);
            bh_feed_report(feed, BH_SOURCE_STATE_UNAVAILABLE, result);
            pause_ms = (DWORD)(BH_CAPTURE_RETRY_NS / 1000000ull);
        }
    }
    bh_camera_close(&session);
    CoUninitialize();
    bh_feed_release(feed);
    return 0u;
}

static void bh_feed_destroy(BhFeed *feed) {
    if (feed == NULL) {
        return;
    }
    AcquireSRWLockExclusive(&feed->publish_lock);
    feed->retired = true;
    bh_common_mailbox_clear(feed->slot);
    bh_gfx_release(feed->texture);
    feed->texture = 0u;
    ReleaseSRWLockExclusive(&feed->publish_lock);
    if (feed->thread != NULL) {
        SetEvent(feed->stop);
        WaitForSingleObject(feed->thread, BH_FEED_CLOSE_TIMEOUT_MS);
        CloseHandle(feed->thread);
        feed->thread = NULL;
    }
    bh_feed_release(feed);
}

static BhFeed *bh_feed_create(const BhSourceDesc *desc) {
    BhFeed *feed = (BhFeed *)calloc(1, sizeof(BhFeed));
    if (feed == NULL) {
        return NULL;
    }
    feed->kind = desc->kind;
    feed->slot = BH_MAX_SOURCES;
    atomic_store_explicit(&feed->owners, 1, memory_order_relaxed);
    atomic_store_explicit(&feed->active, 1u, memory_order_relaxed);
    InitializeSRWLock(&feed->publish_lock);
    feed->stop = CreateEventW(NULL, TRUE, FALSE, NULL);
    feed->wake = CreateEventW(NULL, FALSE, FALSE, NULL);
    feed->period_ms = desc->fps_num != 0u && desc->fps_den != 0u
                          ? (DWORD)(1000ull * desc->fps_den / desc->fps_num)
                          : BH_FEED_DEFAULT_PERIOD_MS;
    feed->period_ms = feed->period_ms != 0u ? feed->period_ms : 1u;
    feed->wanted_width = desc->w;
    feed->wanted_height = desc->h;
    if (feed->stop == NULL || feed->wake == NULL) {
        bh_feed_release(feed);
        return NULL;
    }
    return feed;
}

static uint64_t bh_source_open_feed(const BhSourceDesc *desc) {
    BhFeed *feed = bh_feed_create(desc);
    if (feed == NULL) {
        bh_common_set_error("source could not be created");
        return 0u;
    }
    if (desc->kind == BH_SRC_WINDOW) {
        feed->window = (HWND)(uintptr_t)desc->device;
        if (desc->device == 0u || !IsWindow(feed->window)) {
            bh_common_set_error("window was not found");
            bh_feed_release(feed);
            return 0u;
        }
    } else if (!bh_camera_find(desc->device, feed->camera_link)) {
        bh_common_set_error("camera was not found");
        bh_feed_release(feed);
        return 0u;
    }
    BhSource *source = (BhSource *)calloc(1, sizeof(BhSource));
    if (source == NULL) {
        bh_feed_release(feed);
        return 0u;
    }
    source->feed = feed;
    source->slot = bh_source_slot_reserve();
    feed->slot = source->slot;
    if (source->slot >= BH_MAX_SOURCES) {
        bh_common_set_error("all source slots are in use");
        bh_source_destroy(source);
        return 0u;
    }
    uint64_t handle = bh_handle_add(BH_HANDLE_SOURCE, source);
    if (handle == 0u) {
        bh_source_destroy(source);
        return 0u;
    }
    feed->handle = handle;
    atomic_store_explicit(&feed->owners, 2, memory_order_relaxed);
    feed->thread = (HANDLE)_beginthreadex(NULL, 0, desc->kind == BH_SRC_WINDOW ? bh_window_feed_thread : bh_camera_feed_thread,
                                          feed, 0, NULL);
    if (feed->thread == NULL) {
        atomic_store_explicit(&feed->owners, 1, memory_order_relaxed);
        bh_source_close(handle);
        bh_common_set_error("capture thread could not start");
        return 0u;
    }
    return handle;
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
    if (desc == NULL || (desc->kind != BH_SRC_DISPLAY && desc->kind != BH_SRC_WINDOW && desc->kind != BH_SRC_CAMERA)) {
        bh_common_set_error("only display, window and camera sources are implemented on windows yet");
        return 0u;
    }
    if (!bh_gfx_ensure_device()) {
        return 0u;
    }
    if (desc->kind != BH_SRC_DISPLAY) {
        return bh_source_open_feed(desc);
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
    if (source->feed != NULL) {
        atomic_store_explicit(&source->feed->active, active != 0u ? 1u : 0u, memory_order_release);
        SetEvent(source->feed->wake);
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
