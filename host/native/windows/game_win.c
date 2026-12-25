#include <stdlib.h>
#include <string.h>
#include "win_internal.h"

#define BH_APP_DEFAULT_PERIOD_NS 16666667ull
#define BH_APP_RETRY_NS 250000000ull
#define BH_APP_CAPTURE_BACKOFF_LIMIT_NS 8000000000ull
#define BH_APP_TITLE_CAP 256
#define BH_APP_WINDOW_ON_SCREEN 1u

typedef struct BhAppWindow {
    HWND window;
    DWORD process;
    uint32_t width;
    uint32_t height;
} BhAppWindow;

typedef struct BhAppList {
    BhAppWindow *items;
    size_t count;
    size_t cap;
} BhAppList;

typedef struct BhApp {
    BhPublisher publisher;
    BhWorker worker;
    _Atomic uint32_t active;
    uint64_t period_ns;
    DWORD process;
    HWND window;
    BhWgc capture;
    uint64_t capture_retry_ns;
    uint64_t capture_backoff_ns;
    bool minimized;
} BhApp;

static BOOL CALLBACK bh_app_collect(HWND window, LPARAM parameter) {
    BhAppList *list = (BhAppList *)parameter;
    wchar_t title[BH_APP_TITLE_CAP];
    WINDOWPLACEMENT placement = {0};
    placement.length = sizeof(placement);
    DWORD process = 0u;
    GetWindowThreadProcessId(window, &process);
    if (process == GetCurrentProcessId() || !IsWindowVisible(window) || GetWindow(window, GW_OWNER) != NULL ||
        (GetWindowLongPtrW(window, GWL_EXSTYLE) & WS_EX_TOOLWINDOW) != 0 || GetWindowTextW(window, title, BH_APP_TITLE_CAP) == 0 ||
        bh_dwm_cloaked(window) || !GetWindowPlacement(window, &placement)) {
        return TRUE;
    }
    RECT bounds = placement.rcNormalPosition;
    if (!IsIconic(window)) {
        GetWindowRect(window, &bounds);
    }
    if (bounds.right <= bounds.left || bounds.bottom <= bounds.top) {
        return TRUE;
    }
    BhAppWindow entry = {window, process, (uint32_t)(bounds.right - bounds.left), (uint32_t)(bounds.bottom - bounds.top)};
    for (size_t i = 0; i < list->count; ++i) {
        if (list->items[i].process == process) {
            if ((uint64_t)entry.width * entry.height > (uint64_t)list->items[i].width * list->items[i].height) {
                list->items[i] = entry;
            }
            return TRUE;
        }
    }
    if (list->count == list->cap) {
        size_t cap = list->cap != 0u ? list->cap * 2u : 32u;
        BhAppWindow *items = (BhAppWindow *)realloc(list->items, cap * sizeof(BhAppWindow));
        if (items == NULL) {
            return FALSE;
        }
        list->items = items;
        list->cap = cap;
    }
    list->items[list->count++] = entry;
    return TRUE;
}

static BhAppList bh_app_windows(void) {
    BhAppList list = {0};
    EnumWindows(bh_app_collect, (LPARAM)&list);
    return list;
}

static HWND bh_app_primary_window(DWORD process) {
    BhAppList list = bh_app_windows();
    HWND window = NULL;
    for (size_t i = 0; i < list.count && window == NULL; ++i) {
        window = list.items[i].process == process ? list.items[i].window : NULL;
    }
    free(list.items);
    return window;
}

static void bh_app_executable(DWORD process, uint8_t *out, size_t cap) {
    HANDLE handle = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, process);
    if (handle == NULL) {
        return;
    }
    wchar_t path[1024];
    DWORD length = 1024u;
    if (QueryFullProcessImageNameW(handle, 0, path, &length)) {
        const wchar_t *name = wcsrchr(path, L'\\');
        bh_win_utf8(name != NULL ? name + 1 : path, out, cap);
    }
    CloseHandle(handle);
}

void bh_capture_enum_apps(BhDevice *out, size_t cap, uint64_t *count) {
    BhAppList list = bh_app_windows();
    for (size_t i = 0; i < list.count; ++i) {
        if (out != NULL && *count < cap) {
            BhDevice *device = &out[*count];
            memset(device, 0, sizeof(*device));
            device->id = list.items[i].process;
            device->kind = BH_SRC_APP;
            device->flags = IsIconic(list.items[i].window) ? 0u : BH_APP_WINDOW_ON_SCREEN;
            device->w = list.items[i].width;
            device->h = list.items[i].height;
            wchar_t title[BH_APP_TITLE_CAP] = {0};
            GetWindowTextW(list.items[i].window, title, BH_APP_TITLE_CAP);
            bh_win_utf8(title, device->name, sizeof(device->name));
            bh_app_executable(list.items[i].process, device->uid, sizeof(device->uid));
        }
        *count += 1u;
    }
    free(list.items);
}

static bool bh_app_start_capture(BhApp *app) {
    HRESULT result = bh_wgc_item_for_window(app->window, &app->capture.item);
    if (SUCCEEDED(result)) {
        ID3D11Device *device = bh_gfx_retain_device();
        result = device != NULL ? bh_wgc_start(&app->capture, device) : E_NOINTERFACE;
        BH_RELEASE(device);
    }
    if (FAILED(result)) {
        bh_wgc_stop(&app->capture);
        bh_win_fail("window graphics capture", result);
    }
    return SUCCEEDED(result);
}

static void bh_app_copy(BhApp *app, ID3D11Texture2D *source, BhSizeInt32 content) {
    D3D11_TEXTURE2D_DESC desc;
    ID3D11Texture2D_GetDesc(source, &desc);
    uint32_t width = (uint32_t)content.width < desc.Width ? (uint32_t)content.width : desc.Width;
    uint32_t height = (uint32_t)content.height < desc.Height ? (uint32_t)content.height : desc.Height;
    if (content.width <= 0 || content.height <= 0 || IsIconic(app->window)) {
        return;
    }
    ID3D11Texture2D *target = bh_publisher_begin(&app->publisher, width, height);
    if (target != NULL) {
        D3D11_BOX box = {0, 0, 0, width, height, 1};
        ID3D11DeviceContext_CopySubresourceRegion(bh_gfx_context(), (ID3D11Resource *)target, 0, 0, 0, 0,
                                                  (ID3D11Resource *)source, 0, &box);
        ID3D11DeviceContext_Flush(bh_gfx_context());
        bh_publisher_end(&app->publisher, true, bh_now_ns(), 0u);
        bh_publisher_report(&app->publisher, BH_SOURCE_STATE_ACTIVE, S_OK, 0u);
    }
}

static void bh_app_drain_capture(BhApp *app) {
    void *frame = bh_wgc_latest_frame(&app->capture);
    if (frame == NULL) {
        return;
    }
    ID3D11Texture2D *source = NULL;
    BhSizeInt32 content = {0, 0};
    if (SUCCEEDED(bh_wgc_frame_texture(frame, &source, &content))) {
        bh_app_copy(app, source, content);
    }
    BH_RELEASE(source);
    bh_wgc_close_frame(&frame);
    if (content.width > 0 && content.height > 0 &&
        (content.width != app->capture.size.width || content.height != app->capture.size.height)) {
        bh_wgc_stop(&app->capture);
    }
}

static void bh_app_retry_capture_now(BhApp *app) {
    app->capture_retry_ns = 0u;
    app->capture_backoff_ns = 0u;
}

static void bh_app_resume_capture(BhApp *app, BhWindowSurface *surface) {
    if (bh_now_ns() < app->capture_retry_ns) {
        return;
    }
    if (bh_app_start_capture(app)) {
        bh_app_retry_capture_now(app);
        surface->published = false;
        return;
    }
    uint64_t backoff_ns = app->capture_backoff_ns != 0u ? app->capture_backoff_ns * 2u : BH_APP_RETRY_NS;
    app->capture_backoff_ns = backoff_ns < BH_APP_CAPTURE_BACKOFF_LIMIT_NS ? backoff_ns : BH_APP_CAPTURE_BACKOFF_LIMIT_NS;
    app->capture_retry_ns = bh_now_ns() + app->capture_backoff_ns;
}

static void bh_app_lose_window(BhApp *app, BhWindowSurface *surface) {
    bh_wgc_stop(&app->capture);
    surface->published = false;
    app->window = NULL;
    app->minimized = false;
    bh_publisher_blank(&app->publisher);
    bh_publisher_report(&app->publisher, BH_SOURCE_STATE_UNAVAILABLE, HRESULT_FROM_WIN32(ERROR_INVALID_WINDOW_HANDLE), 0u);
}

static uint64_t bh_app_tick(BhApp *app, BhWindowSurface *surface) {
    if (app->window != NULL && (!IsWindow(app->window) || !IsWindowVisible(app->window))) {
        bh_app_lose_window(app, surface);
    }
    if (app->window == NULL) {
        app->window = bh_app_primary_window(app->process);
        if (app->window == NULL) {
            return BH_APP_RETRY_NS;
        }
        bh_app_retry_capture_now(app);
    }
    bool minimized = IsIconic(app->window) != FALSE;
    if (minimized != app->minimized) {
        app->minimized = minimized;
        surface->published = false;
        bh_app_retry_capture_now(app);
        if (minimized) {
            bh_wgc_stop(&app->capture);
            bh_publisher_blank(&app->publisher);
            bh_publisher_report(&app->publisher, BH_SOURCE_STATE_UNAVAILABLE, S_OK, 0u);
        }
    }
    if (minimized) {
        return app->period_ns;
    }
    if (app->capture.session == NULL) {
        bh_app_resume_capture(app, surface);
    }
    if (app->capture.session == NULL) {
        bh_window_capture(&app->publisher, app->window, surface);
    } else {
        bh_app_drain_capture(app);
    }
    return app->period_ns;
}

static void bh_app_run(void *owner) {
    BhApp *app = (BhApp *)owner;
    CoInitializeEx(NULL, COINIT_MULTITHREADED);
    SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    BhWindowSurface surface;
    bh_window_surface_init(&surface);
    uint64_t pause_ns = 0u;
    while (bh_worker_wait(&app->worker, pause_ns)) {
        if (atomic_load_explicit(&app->active, memory_order_acquire) != 0u) {
            pause_ns = bh_app_tick(app, &surface);
        } else {
            bh_wgc_stop(&app->capture);
            surface.published = false;
            pause_ns = UINT64_MAX;
        }
    }
    bh_wgc_stop(&app->capture);
    bh_window_surface_destroy(&surface);
    CoUninitialize();
}

static void bh_app_dispose(void *owner) {
    free(owner);
}

static void bh_app_set_active(void *impl, bool active) {
    BhApp *app = (BhApp *)impl;
    atomic_store_explicit(&app->active, active ? 1u : 0u, memory_order_release);
    bh_worker_wake(&app->worker);
}

static void bh_app_destroy(void *impl) {
    BhApp *app = (BhApp *)impl;
    bh_publisher_retire(&app->publisher);
    bh_worker_close(&app->worker);
}

static void *bh_app_open(const BhSourceDesc *desc, const uint8_t *config, size_t config_len, uint32_t slot, uint64_t handle) {
    (void)config;
    (void)config_len;
    if (desc->device == 0u || desc->device > 0xffffffffull || bh_app_primary_window((DWORD)desc->device) == NULL) {
        bh_common_set_error("application has no capturable window");
        return NULL;
    }
    BhApp *app = (BhApp *)calloc(1, sizeof(BhApp));
    if (app == NULL || !bh_worker_init(&app->worker, app, bh_app_run, bh_app_dispose)) {
        free(app);
        return NULL;
    }
    bh_publisher_init(&app->publisher, slot, handle, BH_TEXTURE_OPAQUE);
    atomic_store_explicit(&app->active, 1u, memory_order_relaxed);
    app->process = (DWORD)desc->device;
    app->period_ns = desc->fps_num != 0u && desc->fps_den != 0u ? 1000000000ull * desc->fps_den / desc->fps_num
                                                                 : BH_APP_DEFAULT_PERIOD_NS;
    app->period_ns = app->period_ns != 0u ? app->period_ns : BH_APP_DEFAULT_PERIOD_NS;
    if (!bh_worker_start(&app->worker)) {
        bh_app_destroy(app);
        bh_common_set_error("capture thread could not start");
        return NULL;
    }
    return app;
}

const BhSourceProvider bh_app_provider = {bh_app_open, bh_app_destroy, NULL, bh_app_set_active, NULL};
