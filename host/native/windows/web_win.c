#include <limits.h>
#include <objbase.h>
#include <process.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "win_internal.h"

#define BH_WEB_PATH_CAP 1024
#define BH_WEB_VIEW_SURFACES 8u
#define BH_WEB_ENGINE_SLOTS 4u

typedef uint32_t (*BhWebEngineEntry)(const BhWebHost *host, BhWebEngine *out);

typedef struct BhWebView {
    uint32_t engine;
    uint64_t view;
    uint64_t source;
    uint32_t slot;
    uint64_t audio_port;
    uint32_t audio_rate;
    uint32_t audio_channels;
    uint64_t sequence;
    uint64_t surfaces[BH_WEB_VIEW_SURFACES];
    uint32_t next_surface;
    DWORD opening_thread;
    bool opening;
    bool closing;
} BhWebView;

static BhWebEngine g_engines[BH_WEB_ENGINE_SLOTS];
static BhWebHost g_hosts[BH_WEB_ENGINE_SLOTS];
static BhWebView *g_views[BH_MAX_SOURCES];
static CRITICAL_SECTION g_views_critical;
static INIT_ONCE g_views_once = INIT_ONCE_STATIC_INIT;
static SRWLOCK g_open_lock = SRWLOCK_INIT;

static BOOL CALLBACK bh_web_init_critical(PINIT_ONCE once, PVOID parameter, PVOID *context) {
    (void)once;
    (void)parameter;
    (void)context;
    InitializeCriticalSection(&g_views_critical);
    return TRUE;
}

static void bh_web_lock(void) {
    InitOnceExecuteOnce(&g_views_once, bh_web_init_critical, NULL, NULL);
    EnterCriticalSection(&g_views_critical);
}

static void bh_web_unlock(void) {
    LeaveCriticalSection(&g_views_critical);
}

static BhWebView *bh_web_find_opening_locked(uint32_t engine) {
    DWORD thread = GetCurrentThreadId();
    for (uint32_t i = 0; i < BH_MAX_SOURCES; ++i) {
        BhWebView *candidate = g_views[i];
        if (candidate != NULL && candidate->engine == engine && candidate->opening && candidate->view == 0u &&
            candidate->opening_thread == thread) {
            return candidate;
        }
    }
    return NULL;
}

static BhWebView *bh_web_find_locked(uint32_t engine, uint64_t view) {
    for (uint32_t i = 0; i < BH_MAX_SOURCES; ++i) {
        BhWebView *candidate = g_views[i];
        if (candidate != NULL && candidate->engine == engine && candidate->view == view && view != 0u) {
            return candidate;
        }
    }
    return bh_web_find_opening_locked(engine);
}

static bool bh_web_bind_opening(uint32_t engine, uint64_t view_id) {
    bh_web_lock();
    BhWebView *view = bh_web_find_opening_locked(engine);
    bool bound = view != NULL;
    if (bound) {
        view->view = view_id;
    }
    bh_web_unlock();
    return bound;
}

static BhWebView *bh_web_find_source_locked(uint64_t source) {
    for (uint32_t i = 0; i < BH_MAX_SOURCES; ++i) {
        if (g_views[i] != NULL && g_views[i]->source == source && g_views[i]->view != 0u) {
            return g_views[i];
        }
    }
    return NULL;
}

static void bh_web_remember_surface(BhWebView *view, uint64_t handle) {
    for (uint32_t i = 0; i < BH_WEB_VIEW_SURFACES; ++i) {
        if (view->surfaces[i] == handle) {
            return;
        }
    }
    bh_gfx_forget_shared(view->surfaces[view->next_surface]);
    view->surfaces[view->next_surface] = handle;
    view->next_surface = (view->next_surface + 1u) % BH_WEB_VIEW_SURFACES;
}

static void bh_web_on_frame(void *context, uint64_t view_id, const BhSurface *surface, uint64_t pts_ns) {
    if (surface == NULL || surface->kind != BH_SURFACE_DXGI_NT_HANDLE) {
        return;
    }
    bh_web_lock();
    BhWebView *view = bh_web_find_locked((uint32_t)(uintptr_t)context, view_id);
    if (view != NULL) {
        uint32_t width = 0u;
        uint32_t height = 0u;
        uint32_t flags = ((surface->flags & 1u) != 0u ? BH_TEXTURE_PREMULTIPLIED : 0u) |
                         ((surface->flags & 2u) != 0u ? BH_TEXTURE_FLIP_Y : 0u);
        uint64_t texture = bh_gfx_import_shared(surface->handle, flags, &width, &height);
        if (texture != 0u) {
            bh_web_remember_surface(view, surface->handle);
            BhSourceFrame frame = {0};
            frame.source = view->source;
            frame.texture = texture;
            frame.pts_ns = pts_ns;
            frame.seq = ++view->sequence;
            frame.width = width;
            frame.height = height;
            frame.format = surface->format;
            frame.flags = surface->flags;
            bh_common_mailbox_publish(view->slot, &frame);
        }
    }
    bh_web_unlock();
}

static void bh_web_on_audio(void *context, uint64_t view_id, const float *pcm, size_t frames, uint32_t channels, uint32_t rate,
                            uint64_t pts_ns) {
    bh_web_lock();
    BhWebView *view = bh_web_find_locked((uint32_t)(uintptr_t)context, view_id);
    if (view != NULL) {
        if (view->audio_port == 0u || view->audio_rate != rate || view->audio_channels != channels) {
            bh_audio_close(view->audio_port);
            view->audio_port = bh_audio_open_passive(rate, channels);
            view->audio_rate = rate;
            view->audio_channels = channels;
            if (view->audio_port != 0u) {
                bh_win_event(BH_EV_WEB_AUDIO_PORT, 0u, view->source, view->audio_port);
            }
        }
        bh_audio_feed_passive(view->audio_port, pcm, frames, channels, pts_ns);
    }
    bh_web_unlock();
}

static void bh_web_on_event(void *context, uint64_t view_id, uint32_t kind, uint32_t code, const uint8_t *text, size_t len) {
    BhEvent event = {0};
    event.kind = kind;
    event.code = code;
    event.a = len;
    if (code == BH_WEB_STATE_ALPHA && text != NULL && len == sizeof(event.a) + sizeof(event.b)) {
        memcpy(&event.a, text, sizeof(event.a));
        memcpy(&event.b, text + sizeof(event.a), sizeof(event.b));
    }
    bh_web_lock();
    BhWebView *view = bh_web_find_locked((uint32_t)(uintptr_t)context, view_id);
    if (view != NULL) {
        event.subject = view->source;
        event.t_ns = bh_now_ns();
        bh_common_event_push(&event);
    }
    bh_web_unlock();
}

static HMODULE bh_web_load_library(const uint8_t *path, size_t len, const wchar_t *fallback) {
    wchar_t wide[BH_WEB_PATH_CAP];
    if (bh_win_wide(path, len, wide, BH_WEB_PATH_CAP) == 0) {
        lstrcpynW(wide, fallback, BH_WEB_PATH_CAP);
    }
    bool absolute = (wide[0] != L'\0' && wide[1] == L':') || (wide[0] == L'\\' && wide[1] == L'\\');
    DWORD search = absolute ? LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_DEFAULT_DIRS
                            : LOAD_LIBRARY_SEARCH_APPLICATION_DIR;
    return LoadLibraryExW(wide, NULL, search);
}

static BhWebEngine bh_web_engine(uint32_t engine) {
    bh_web_lock();
    BhWebEngine found = g_engines[engine];
    bh_web_unlock();
    return found;
}

static void bh_web_install_engine(const BhWebEngine *engine) {
    bh_web_lock();
    g_engines[engine->engine] = *engine;
    bh_web_unlock();
}

static uint32_t bh_web_load_servo(const uint8_t *path, size_t len) {
    HMODULE module = bh_web_load_library(path, len, L"bloody_servo_bridge.dll");
    if (module == NULL) {
        return bh_win_fail("servo_bridge load", HRESULT_FROM_WIN32(GetLastError()));
    }
    BhWebEngineEntry entry = (BhWebEngineEntry)(void *)GetProcAddress(module, "bh_web_engine_entry");
    BhWebHost *host = &g_hosts[BH_ENGINE_SERVO];
    host->abi = BH_ABI_VERSION;
    host->ctx = (void *)(uintptr_t)BH_ENGINE_SERVO;
    host->frame = bh_web_on_frame;
    host->audio = bh_web_on_audio;
    host->event = bh_web_on_event;
    host->now_ns = bh_now_ns;
    BhWebEngine engine = {0};
    if (entry == NULL || entry(host, &engine) == 0u || engine.abi != BH_ABI_VERSION || engine.engine != BH_ENGINE_SERVO ||
        engine.open == NULL || engine.close == NULL) {
        FreeLibrary(module);
        return bh_win_refuse("servo_bridge does not implement the web engine ABI");
    }
    bh_web_install_engine(&engine);
    return 1u;
}

#define BH_WV2_OPEN_TIMEOUT_MS 32000u
#define BH_WV2_STEP_TIMEOUT_MS 15000u
#define BH_WV2_CLOSE_TIMEOUT_MS 5000u
#define BH_WV2_SHUTDOWN_TIMEOUT_MS 10000u
#define BH_WV2_QUEUE_TIMEOUT_MS 1000u
#define BH_WV2_PAINT_CALLBACK_TIMEOUT_MS 2000u
#define BH_WV2_PAINT_FRAME_TIMEOUT_MS 500u
#define BH_WV2_SETTLED_OPACITY 1.0f
#define BH_WV2_RECOMPOSE_OPACITY 0.9999f
#define BH_ASYNC_STATUS_STARTED 0
#define BH_WV2_DEFAULT_FPS 30u
#define BH_WV2_MAX_FPS 60u
#define BH_WV2_COMMAND_MESSAGE (WM_APP + 1u)
#define BH_WV2_PRESENTED_MESSAGE (WM_APP + 2u)
#define BH_WV2_RECOMPOSE_MESSAGE (WM_APP + 3u)
#define BH_WV2_PAINT_TIMER 1u
#define BH_WV2_CAPTURE_TIMER 2u
#define BH_WV2_PENDING_CLOSES 32u
#define BH_WV2_TICK_GAP_NS 100000000ull
#define BH_WV2_WINDOW_CLASS L"BloodyObsWebView"
#define BH_WV2_CLIENT_KEY L"Microsoft\\EdgeUpdate\\Clients\\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}"

#define BH_SLOT_ENVIRONMENT3_CREATE_COMPOSITION_CONTROLLER 9u
#define BH_SLOT_COMPOSITION_PUT_ROOT_VISUAL_TARGET 4u
#define BH_SLOT_COMPOSITION_SEND_MOUSE_INPUT 5u
#define BH_SLOT_CONTROLLER_PUT_IS_VISIBLE 4u
#define BH_SLOT_CONTROLLER_PUT_BOUNDS 6u
#define BH_SLOT_CONTROLLER_CLOSE 24u
#define BH_SLOT_CONTROLLER_GET_CORE_WEBVIEW 25u
#define BH_SLOT_CONTROLLER2_PUT_DEFAULT_BACKGROUND 27u
#define BH_SLOT_CONTROLLER3_PUT_RASTERIZATION_SCALE 29u
#define BH_SLOT_CONTROLLER3_PUT_DETECT_SCALE_CHANGES 31u
#define BH_SLOT_CONTROLLER3_PUT_BOUNDS_MODE 35u
#define BH_SLOT_WEBVIEW_NAVIGATE 5u
#define BH_SLOT_WEBVIEW_ADD_NAVIGATION_COMPLETED 15u
#define BH_SLOT_WEBVIEW_REMOVE_NAVIGATION_COMPLETED 16u
#define BH_SLOT_WEBVIEW_ADD_PROCESS_FAILED 25u
#define BH_SLOT_WEBVIEW_REMOVE_PROCESS_FAILED 26u
#define BH_SLOT_WEBVIEW_EXECUTE_SCRIPT 29u
#define BH_SLOT_WEBVIEW_RELOAD 31u
#define BH_SLOT_WEBVIEW_CALL_DEVTOOLS 36u
#define BH_SLOT_WEBVIEW8_PUT_IS_MUTED 84u
#define BH_SLOT_NAVIGATION_ARGS_GET_IS_SUCCESS 3u
#define BH_SLOT_COMPOSITOR_CREATE_CONTAINER_VISUAL 9u
#define BH_SLOT_VISUAL_PUT_IS_VISIBLE 19u
#define BH_SLOT_VISUAL_PUT_OPACITY 23u
#define BH_SLOT_VISUAL_PUT_SIZE 36u
#define BH_SLOT_CAPTURE_STATICS_CREATE_FROM_VISUAL 6u
#define BH_SLOT_CLOSABLE_CLOSE 6u
#define BH_SLOT_QUEUE_CONTROLLER_SHUTDOWN 7u
#define BH_SLOT_ASYNC_INFO_GET_STATUS 7u

static const GUID bh_iid_environment_completed = {0x4e8a3389, 0xc9d8, 0x4bd2, {0xb6, 0xb5, 0x12, 0x4f, 0xee, 0x6c, 0xc1, 0x4d}};
static const GUID bh_iid_composition_completed = {0x02fab84b, 0x1428, 0x4fb7, {0xad, 0x45, 0x1b, 0x2e, 0x64, 0x73, 0x61, 0x84}};
static const GUID bh_iid_navigation_completed = {0xd33a35bf, 0x1c49, 0x4f98, {0x93, 0xab, 0x00, 0x6e, 0x05, 0x33, 0xfe, 0x1c}};
static const GUID bh_iid_process_failed = {0x79e0aea4, 0x990b, 0x42d9, {0xaa, 0x1d, 0x0f, 0xcc, 0x2e, 0x5b, 0xc7, 0xf1}};
static const GUID bh_iid_devtools_completed = {0x5c4889f0, 0x5ef6, 0x4c5a, {0x95, 0x2c, 0xd8, 0xf1, 0xb9, 0x2d, 0x05, 0x74}};
static const GUID bh_iid_environment3 = {0x80a22ae3, 0xbe7c, 0x4ce2, {0xaf, 0xe1, 0x5a, 0x50, 0x05, 0x6c, 0xde, 0xeb}};
static const GUID bh_iid_controller = {0x4d00c0d1, 0x9434, 0x4eb6, {0x80, 0x78, 0x86, 0x97, 0xa5, 0x60, 0x33, 0x4f}};
static const GUID bh_iid_controller2 = {0xc979903e, 0xd4ca, 0x4228, {0x92, 0xeb, 0x47, 0xee, 0x3f, 0xa9, 0x6e, 0xab}};
static const GUID bh_iid_controller3 = {0xf9614724, 0x5d2b, 0x41dc, {0xae, 0xf7, 0x73, 0xd6, 0x2b, 0x51, 0x54, 0x3b}};
static const GUID bh_iid_webview8 = {0xe9632730, 0x6e1e, 0x43ab, {0xb7, 0xb8, 0x7b, 0x2c, 0x9e, 0x62, 0xe0, 0x94}};
static const GUID bh_iid_compositor = {0xb403ca50, 0x7f8c, 0x4e83, {0x98, 0x5f, 0xcc, 0x45, 0x06, 0x00, 0x36, 0xd8}};
static const GUID bh_iid_visual = {0x117e202d, 0xa859, 0x4c89, {0x87, 0x3b, 0xc2, 0xaa, 0x56, 0x67, 0x88, 0xe3}};
static const GUID bh_iid_capture_item_statics = {0xa87ebea5, 0x457c, 0x5788, {0xab, 0x47, 0x0c, 0xf1, 0xd3, 0x63, 0x7e, 0x74}};
static const GUID bh_iid_async_info = {0x00000036, 0x0000, 0x0000, {0xc0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x46}};
static const GUID bh_iid_closable = {0x30d5a829, 0x7fa4, 0x4026, {0x83, 0xbb, 0xd7, 0x5b, 0xae, 0x4e, 0xa9, 0x9e}};

typedef struct BhVector2 {
    float x;
    float y;
} BhVector2;

typedef struct BhColor {
    BYTE alpha;
    BYTE red;
    BYTE green;
    BYTE blue;
} BhColor;

typedef struct BhDispatcherQueueOptions {
    DWORD size;
    int thread_type;
    int apartment_type;
} BhDispatcherQueueOptions;

typedef struct BhRegistrationToken {
    __int64 value;
} BhRegistrationToken;

typedef HRESULT(STDAPICALLTYPE *BhCreateWithOptions)(PCWSTR browser_folder, PCWSTR user_data, void *options, void *handler);
typedef HRESULT(STDMETHODCALLTYPE *BhCreateInternal)(bool running_instance, int runtime_type, PCWSTR user_data, void *options, void *handler);
typedef HRESULT(WINAPI *BhRoInitialize)(int type);
typedef void(WINAPI *BhRoUninitialize)(void);
typedef HRESULT(WINAPI *BhRoActivateInstance)(void *class_id, void **instance);
typedef HRESULT(WINAPI *BhWindowsCreateString)(PCWSTR source, UINT32 length, void **string);
typedef HRESULT(WINAPI *BhWindowsDeleteString)(void *string);
typedef HRESULT(WINAPI *BhCreateDispatcherQueue)(BhDispatcherQueueOptions options, void **controller);

typedef HRESULT(STDMETHODCALLTYPE *BhMethod)(void *self);
typedef HRESULT(STDMETHODCALLTYPE *BhMethodBool)(void *self, BOOL value);
typedef HRESULT(STDMETHODCALLTYPE *BhMethodByte)(void *self, BYTE value);
typedef HRESULT(STDMETHODCALLTYPE *BhMethodInt)(void *self, int value);
typedef HRESULT(STDMETHODCALLTYPE *BhMethodFloat)(void *self, float value);
typedef HRESULT(STDMETHODCALLTYPE *BhMethodDouble)(void *self, double value);
typedef HRESULT(STDMETHODCALLTYPE *BhMethodGet)(void *self, void **out);
typedef HRESULT(STDMETHODCALLTYPE *BhMethodGetBool)(void *self, BOOL *out);
typedef HRESULT(STDMETHODCALLTYPE *BhMethodPointer)(void *self, void *value);
typedef HRESULT(STDMETHODCALLTYPE *BhMethodText)(void *self, PCWSTR text);
typedef HRESULT(STDMETHODCALLTYPE *BhMethodTextHandler)(void *self, PCWSTR text, void *handler);
typedef HRESULT(STDMETHODCALLTYPE *BhMethodDevTools)(void *self, PCWSTR method, PCWSTR parameters, void *handler);
typedef HRESULT(STDMETHODCALLTYPE *BhMethodCreateController)(void *self, HWND parent, void *handler);
typedef HRESULT(STDMETHODCALLTYPE *BhMethodAddHandler)(void *self, void *handler, BhRegistrationToken *token);
typedef HRESULT(STDMETHODCALLTYPE *BhMethodRemoveHandler)(void *self, BhRegistrationToken token);
typedef HRESULT(STDMETHODCALLTYPE *BhMethodGetInt)(void *self, int *out);
typedef HRESULT(STDMETHODCALLTYPE *BhMethodRect)(void *self, RECT bounds);
typedef HRESULT(STDMETHODCALLTYPE *BhMethodColor)(void *self, BhColor color);
typedef HRESULT(STDMETHODCALLTYPE *BhMethodVector)(void *self, BhVector2 size);
typedef HRESULT(STDMETHODCALLTYPE *BhMethodMouse)(void *self, int kind, int keys, UINT32 data, POINT point);
typedef HRESULT(STDMETHODCALLTYPE *BhMethodCreateSession)(void *self, void *item, void **session);

typedef struct BhWinrt {
    BhRoInitialize initialize;
    BhRoUninitialize uninitialize;
    BhRoActivateInstance activate;
    BhWindowsCreateString create_string;
    BhWindowsDeleteString delete_string;
    BhCreateDispatcherQueue create_queue;
} BhWinrt;

typedef enum BhWv2Paint {
    BH_WV2_PAINT_SETTLED,
    BH_WV2_PAINT_AWAITS_CALLBACK,
    BH_WV2_PAINT_AWAITS_FRAME
} BhWv2Paint;

typedef struct BhWv2View {
    uint64_t id;
    _Atomic long owners;
    HANDLE ready;
    HANDLE stop;
    HANDLE finished;
    HWND window;
    uint32_t width;
    uint32_t height;
    uint32_t fps;
    wchar_t *url;
    wchar_t *css;
    bool opened;
    bool suspended;
    bool closing;
    bool recomposed;
    BhWv2Paint paint;
    uint64_t navigation;
    _Atomic bool painted;
    _Atomic uint64_t awaited_navigation;
    BhWgcRetry capture_retry;
    BhRegistrationToken navigation_token;
    BhRegistrationToken process_token;
    ID3D11Device *device;
    HRESULT status;
    const char *stage;
    _Atomic uint64_t texture;
    void *queue_controller;
    void *compositor;
    void *root_visual;
    void *visual;
    void *environment;
    void *composition;
    void *controller;
    void *webview;
    SRWLOCK capture_lock;
    BhWgc capture;
    uint64_t next_frame_ns;
    uint64_t last_tick_ns;
    bool ticked_late;
} BhWv2View;

typedef struct BhWv2Handler {
    const void *table;
    _Atomic long references;
    const GUID *iid;
    BhWv2View *view;
    uint64_t navigation;
    bool done;
    HRESULT status;
    IUnknown *created;
} BhWv2Handler;

typedef struct BhWv2Command {
    bool is_input;
    uint32_t op;
    BhInput input;
    wchar_t *text;
} BhWv2Command;

static BhWinrt g_winrt;
static HMODULE g_wv2_module;
static BhCreateWithOptions g_wv2_loader;
static BhCreateInternal g_wv2_client;
static BhWv2View *g_wv2_views[BH_MAX_SOURCES];
static SRWLOCK g_wv2_lock = SRWLOCK_INIT;
static uint64_t g_wv2_next_id;
static uint32_t g_wv2_workers;
static CONDITION_VARIABLE g_wv2_worker_ended = CONDITION_VARIABLE_INIT;
static _Atomic long g_wv2_live_views;
static BhWv2View *g_wv2_closing[BH_WV2_PENDING_CLOSES];
static uint32_t g_wv2_closing_count;
static void *g_wv2_copied_frames[BH_MAX_SOURCES];
static uint32_t g_wv2_copied_count;
static SRWLOCK g_wv2_copied_lock = SRWLOCK_INIT;

static void *bh_com_method(void *object, uint32_t slot) {
    return (*(void ***)object)[slot];
}

static HRESULT bh_com_query(void *object, const GUID *iid, void **out) {
    return IUnknown_QueryInterface((IUnknown *)object, iid, out);
}

static void bh_com_release(void **object) {
    if (*object != NULL) {
        IUnknown_Release((IUnknown *)*object);
        *object = NULL;
    }
}

static void bh_com_close(void **object) {
    void *closable = NULL;
    if (*object != NULL && SUCCEEDED(bh_com_query(*object, &bh_iid_closable, &closable))) {
        ((BhMethod)bh_com_method(closable, BH_SLOT_CLOSABLE_CLOSE))(closable);
        bh_com_release(&closable);
    }
    bh_com_release(object);
}

static void bh_web_publish_texture(uint64_t view_id, uint64_t texture, uint32_t width, uint32_t height, uint64_t pts_ns) {
    bh_web_lock();
    BhWebView *view = bh_web_find_locked(BH_ENGINE_CHROME, view_id);
    if (view != NULL) {
        BhSourceFrame frame = {0};
        frame.source = view->source;
        frame.texture = texture;
        frame.pts_ns = pts_ns;
        frame.seq = ++view->sequence;
        frame.width = width;
        frame.height = height;
        frame.format = BH_IMAGE_FORMAT_BGRA8;
        frame.flags = 1u;
        bh_common_mailbox_publish(view->slot, &frame);
    }
    bh_web_unlock();
}

static void bh_wv2_emit(const BhWv2View *view, uint32_t state) {
    bh_web_on_event((void *)(uintptr_t)BH_ENGINE_CHROME, view->id, BH_EV_WEB_STATE, state, NULL, 0u);
}

static void bh_wv2_release(BhWv2View *view);

static HRESULT STDMETHODCALLTYPE bh_wv2_handler_query(BhWv2Handler *handler, REFIID iid, void **out) {
    if (IsEqualIID(iid, &IID_IUnknown) || IsEqualIID(iid, handler->iid)) {
        *out = handler;
        atomic_fetch_add_explicit(&handler->references, 1, memory_order_relaxed);
        return S_OK;
    }
    *out = NULL;
    return E_NOINTERFACE;
}

static ULONG STDMETHODCALLTYPE bh_wv2_handler_add_reference(BhWv2Handler *handler) {
    return (ULONG)(atomic_fetch_add_explicit(&handler->references, 1, memory_order_relaxed) + 1);
}

static ULONG STDMETHODCALLTYPE bh_wv2_handler_release(BhWv2Handler *handler) {
    long left = atomic_fetch_sub_explicit(&handler->references, 1, memory_order_acq_rel) - 1;
    if (left == 0) {
        if (handler->created != NULL) {
            IUnknown_Release(handler->created);
        }
        bh_wv2_release(handler->view);
        free(handler);
    }
    return (ULONG)left;
}

static HRESULT STDMETHODCALLTYPE bh_wv2_completed(BhWv2Handler *handler, HRESULT status, IUnknown *created) {
    handler->status = status;
    if (SUCCEEDED(status) && created != NULL) {
        IUnknown_AddRef(created);
        handler->created = created;
    }
    handler->done = true;
    return S_OK;
}

static void bh_wv2_apply_css(const BhWv2View *view);
static void bh_wv2_request_paint(BhWv2View *view);
static void bh_wv2_forget_paint(BhWv2View *view);
static void bh_wv2_await_painted_frame(BhWv2View *view);

static HRESULT STDMETHODCALLTYPE bh_wv2_painted(BhWv2Handler *handler, HRESULT status, PCWSTR evaluation) {
    BhWv2View *view = handler->view;
    if (SUCCEEDED(status) && evaluation != NULL && wcsstr(evaluation, L"\"exceptionDetails\"") == NULL && !view->closing &&
        view->paint == BH_WV2_PAINT_AWAITS_CALLBACK && handler->navigation == view->navigation) {
        bh_wv2_await_painted_frame(view);
    }
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE bh_wv2_navigated(BhWv2Handler *handler, void *sender, void *arguments) {
    (void)sender;
    if (handler->view->closing) {
        return S_OK;
    }
    BOOL succeeded = FALSE;
    if (arguments != NULL) {
        ((BhMethodGetBool)bh_com_method(arguments, BH_SLOT_NAVIGATION_ARGS_GET_IS_SUCCESS))(arguments, &succeeded);
    }
    if (succeeded) {
        bh_wv2_apply_css(handler->view);
        bh_wv2_request_paint(handler->view);
    } else {
        bh_wv2_forget_paint(handler->view);
        bh_wv2_emit(handler->view, BH_WEB_STATE_FAILED);
    }
    return S_OK;
}

static HRESULT STDMETHODCALLTYPE bh_wv2_crashed(BhWv2Handler *handler, void *sender, void *arguments) {
    (void)sender;
    (void)arguments;
    if (!handler->view->closing) {
        bh_wv2_emit(handler->view, BH_WEB_STATE_CRASHED);
    }
    return S_OK;
}

static const struct {
    void *query;
    void *add_reference;
    void *release;
    void *invoke;
} bh_wv2_completed_table = {(void *)bh_wv2_handler_query, (void *)bh_wv2_handler_add_reference, (void *)bh_wv2_handler_release,
                            (void *)bh_wv2_completed},
  bh_wv2_navigated_table = {(void *)bh_wv2_handler_query, (void *)bh_wv2_handler_add_reference, (void *)bh_wv2_handler_release,
                            (void *)bh_wv2_navigated},
  bh_wv2_painted_table = {(void *)bh_wv2_handler_query, (void *)bh_wv2_handler_add_reference, (void *)bh_wv2_handler_release,
                          (void *)bh_wv2_painted},
  bh_wv2_crashed_table = {(void *)bh_wv2_handler_query, (void *)bh_wv2_handler_add_reference, (void *)bh_wv2_handler_release,
                          (void *)bh_wv2_crashed};

static BhWv2Handler *bh_wv2_handler(const void *table, const GUID *iid, BhWv2View *view) {
    BhWv2Handler *handler = (BhWv2Handler *)calloc(1, sizeof(BhWv2Handler));
    if (handler != NULL) {
        handler->table = table;
        handler->iid = iid;
        handler->view = view;
        handler->navigation = view->navigation;
        atomic_fetch_add_explicit(&view->owners, 1, memory_order_relaxed);
        atomic_store_explicit(&handler->references, 1, memory_order_relaxed);
    }
    return handler;
}

static void bh_wv2_pump(void) {
    MSG message;
    while (PeekMessageW(&message, NULL, 0, 0, PM_REMOVE)) {
        TranslateMessage(&message);
        DispatchMessageW(&message);
    }
}

static bool bh_wv2_await(BhWv2View *view, const BhWv2Handler *handler) {
    ULONGLONG deadline = GetTickCount64() + BH_WV2_STEP_TIMEOUT_MS;
    for (;;) {
        bh_wv2_pump();
        if (handler->done) {
            return true;
        }
        if (GetTickCount64() >= deadline ||
            MsgWaitForMultipleObjects(1, &view->stop, FALSE, 20u, QS_ALLINPUT) == WAIT_OBJECT_0) {
            return false;
        }
    }
}

static bool bh_wv2_step(BhWv2View *view, const char *stage, HRESULT result) {
    if (FAILED(result)) {
        view->stage = stage;
        view->status = result;
        return false;
    }
    return true;
}

static HRESULT bh_wv2_class(const wchar_t *name, void **class_id) {
    return g_winrt.create_string(name, (UINT32)wcslen(name), class_id);
}

static bool bh_wv2_create_visual(BhWv2View *view) {
    BhDispatcherQueueOptions options = {sizeof(options), 2, 0};
    if (!bh_wv2_step(view, "dispatcher queue", g_winrt.create_queue(options, &view->queue_controller))) {
        return false;
    }
    void *class_id = NULL;
    void *inspectable = NULL;
    HRESULT result = bh_wv2_class(L"Windows.UI.Composition.Compositor", &class_id);
    if (SUCCEEDED(result)) {
        result = g_winrt.activate(class_id, &inspectable);
        g_winrt.delete_string(class_id);
    }
    if (SUCCEEDED(result)) {
        result = bh_com_query(inspectable, &bh_iid_compositor, &view->compositor);
    }
    bh_com_release(&inspectable);
    if (SUCCEEDED(result)) {
        result = ((BhMethodGet)bh_com_method(view->compositor, BH_SLOT_COMPOSITOR_CREATE_CONTAINER_VISUAL))(view->compositor,
                                                                                                        &view->root_visual);
    }
    if (SUCCEEDED(result)) {
        result = bh_com_query(view->root_visual, &bh_iid_visual, &view->visual);
    }
    if (SUCCEEDED(result)) {
        BhVector2 size = {(float)view->width, (float)view->height};
        result = ((BhMethodVector)bh_com_method(view->visual, BH_SLOT_VISUAL_PUT_SIZE))(view->visual, size);
    }
    if (SUCCEEDED(result)) {
        result = ((BhMethodByte)bh_com_method(view->visual, BH_SLOT_VISUAL_PUT_IS_VISIBLE))(view->visual, 1u);
    }
    return bh_wv2_step(view, "composition visual", result);
}

static bool bh_wv2_append_profile(wchar_t *path, DWORD used, DWORD cap) {
    static const wchar_t suffix[] = L"\\bloody-obs-webview2";
    const DWORD suffix_length = (DWORD)(sizeof(suffix) / sizeof(suffix[0]) - 1u);
    if (used == 0u || used >= cap) {
        return false;
    }
    while (used > 0u && path[used - 1u] == L'\\') {
        used -= 1u;
    }
    if (used == 0u || suffix_length >= cap - used) {
        return false;
    }
    memcpy(path + used, suffix, sizeof(suffix));
    return true;
}

static bool bh_wv2_user_data(wchar_t *out, DWORD cap) {
    return bh_wv2_append_profile(out, GetEnvironmentVariableW(L"LOCALAPPDATA", out, cap), cap) ||
           bh_wv2_append_profile(out, GetTempPathW(cap, out), cap);
}

static bool bh_wv2_create_environment(BhWv2View *view) {
    wchar_t user_data[BH_WEB_PATH_CAP];
    if (!bh_wv2_user_data(user_data, BH_WEB_PATH_CAP)) {
        return bh_wv2_step(view, "user data folder", HRESULT_FROM_WIN32(ERROR_BUFFER_OVERFLOW));
    }
    BhWv2Handler *handler = bh_wv2_handler(&bh_wv2_completed_table, &bh_iid_environment_completed, view);
    if (handler == NULL) {
        return bh_wv2_step(view, "environment handler", E_OUTOFMEMORY);
    }
    HRESULT result = g_wv2_loader != NULL ? g_wv2_loader(NULL, user_data, NULL, handler)
                                          : g_wv2_client(true, 0, user_data, NULL, handler);
    if (SUCCEEDED(result)) {
        result = bh_wv2_await(view, handler) ? handler->status : HRESULT_FROM_WIN32(ERROR_TIMEOUT);
    }
    if (SUCCEEDED(result)) {
        result = handler->created != NULL ? bh_com_query(handler->created, &bh_iid_environment3, &view->environment) : E_FAIL;
    }
    bh_wv2_handler_release(handler);
    return bh_wv2_step(view, "WebView2 environment", result);
}

static bool bh_wv2_create_controller(BhWv2View *view) {
    BhWv2Handler *handler = bh_wv2_handler(&bh_wv2_completed_table, &bh_iid_composition_completed, view);
    if (handler == NULL) {
        return bh_wv2_step(view, "controller handler", E_OUTOFMEMORY);
    }
    HRESULT result = ((BhMethodCreateController)bh_com_method(
        view->environment, BH_SLOT_ENVIRONMENT3_CREATE_COMPOSITION_CONTROLLER))(view->environment, view->window, handler);
    if (SUCCEEDED(result)) {
        result = bh_wv2_await(view, handler) ? handler->status : HRESULT_FROM_WIN32(ERROR_TIMEOUT);
    }
    if (SUCCEEDED(result)) {
        if (handler->created != NULL) {
            view->composition = handler->created;
            handler->created = NULL;
            result = bh_com_query(view->composition, &bh_iid_controller, &view->controller);
        } else {
            result = E_FAIL;
        }
    }
    bh_wv2_handler_release(handler);
    return bh_wv2_step(view, "composition controller", result);
}

static HRESULT bh_wv2_subscribe(BhWv2View *view, uint32_t slot, const void *table, const GUID *iid,
                                BhRegistrationToken *token) {
    BhWv2Handler *handler = bh_wv2_handler(table, iid, view);
    if (handler == NULL) {
        return E_OUTOFMEMORY;
    }
    HRESULT result = ((BhMethodAddHandler)bh_com_method(view->webview, slot))(view->webview, handler, token);
    bh_wv2_handler_release(handler);
    return result;
}

static void bh_wv2_unsubscribe(BhWv2View *view, uint32_t slot, BhRegistrationToken *token) {
    if (view->webview != NULL && token->value != 0) {
        ((BhMethodRemoveHandler)bh_com_method(view->webview, slot))(view->webview, *token);
    }
    token->value = 0;
}

static bool bh_wv2_configure(BhWv2View *view) {
    HRESULT result = ((BhMethodPointer)bh_com_method(view->composition, BH_SLOT_COMPOSITION_PUT_ROOT_VISUAL_TARGET))(
        view->composition, view->root_visual);
    void *scaled = NULL;
    if (SUCCEEDED(result) && SUCCEEDED(bh_com_query(view->controller, &bh_iid_controller3, &scaled))) {
        ((BhMethodBool)bh_com_method(scaled, BH_SLOT_CONTROLLER3_PUT_DETECT_SCALE_CHANGES))(scaled, FALSE);
        ((BhMethodDouble)bh_com_method(scaled, BH_SLOT_CONTROLLER3_PUT_RASTERIZATION_SCALE))(scaled, 1.0);
        ((BhMethodInt)bh_com_method(scaled, BH_SLOT_CONTROLLER3_PUT_BOUNDS_MODE))(scaled, 0);
        bh_com_release(&scaled);
    }
    if (SUCCEEDED(result)) {
        RECT bounds = {0, 0, (LONG)view->width, (LONG)view->height};
        result = ((BhMethodRect)bh_com_method(view->controller, BH_SLOT_CONTROLLER_PUT_BOUNDS))(view->controller, bounds);
    }
    void *colored = NULL;
    if (SUCCEEDED(result) && SUCCEEDED(bh_com_query(view->controller, &bh_iid_controller2, &colored))) {
        BhColor transparent = {0};
        ((BhMethodColor)bh_com_method(colored, BH_SLOT_CONTROLLER2_PUT_DEFAULT_BACKGROUND))(colored, transparent);
        bh_com_release(&colored);
    }
    if (SUCCEEDED(result)) {
        result = ((BhMethodBool)bh_com_method(view->controller, BH_SLOT_CONTROLLER_PUT_IS_VISIBLE))(view->controller, TRUE);
    }
    if (SUCCEEDED(result)) {
        result = ((BhMethodGet)bh_com_method(view->controller, BH_SLOT_CONTROLLER_GET_CORE_WEBVIEW))(view->controller,
                                                                                                  &view->webview);
    }
    if (!bh_wv2_step(view, "controller setup", result)) {
        return false;
    }
    result = bh_wv2_subscribe(view, BH_SLOT_WEBVIEW_ADD_NAVIGATION_COMPLETED, &bh_wv2_navigated_table,
                              &bh_iid_navigation_completed, &view->navigation_token);
    if (SUCCEEDED(result)) {
        result = bh_wv2_subscribe(view, BH_SLOT_WEBVIEW_ADD_PROCESS_FAILED, &bh_wv2_crashed_table, &bh_iid_process_failed,
                                  &view->process_token);
    }
    return bh_wv2_step(view, "event subscription", result);
}

static HRESULT bh_wv2_open_capture(const BhWv2View *view, BhWgc *capture) {
    void *statics = NULL;
    HRESULT result = bh_winrt_factory(L"Windows.Graphics.Capture.GraphicsCaptureItem", &bh_iid_capture_item_statics, &statics);
    if (SUCCEEDED(result)) {
        result = ((BhMethodCreateSession)bh_com_method(statics, BH_SLOT_CAPTURE_STATICS_CREATE_FROM_VISUAL))(
            statics, view->visual, &capture->item);
    }
    bh_com_release(&statics);
    if (SUCCEEDED(result)) {
        capture->size = (BhSizeInt32){(INT32)view->width, (INT32)view->height};
        result = bh_wgc_start(capture, view->device, false);
    }
    return result;
}

static void bh_wv2_swap_capture(BhWv2View *view, BhWgc *capture) {
    AcquireSRWLockExclusive(&view->capture_lock);
    BhWgc previous = view->capture;
    view->capture = *capture;
    view->next_frame_ns = 0u;
    ReleaseSRWLockExclusive(&view->capture_lock);
    *capture = previous;
}

static bool bh_wv2_capturing(BhWv2View *view) {
    AcquireSRWLockShared(&view->capture_lock);
    bool capturing = view->capture.session != NULL;
    ReleaseSRWLockShared(&view->capture_lock);
    return capturing;
}

static void bh_wv2_stop_capture(BhWv2View *view) {
    BhWgc capture = {0};
    bh_wv2_swap_capture(view, &capture);
    bh_wgc_stop(&capture);
}

static bool bh_wv2_start_capture(BhWv2View *view) {
    uint64_t texture = bh_gfx_add_texture(BH_GFX_TEXTURE, view->width, view->height, DXGI_FORMAT_B8G8R8A8_UNORM, NULL,
                                          BH_TEXTURE_PREMULTIPLIED);
    atomic_store_explicit(&view->texture, texture, memory_order_release);
    if (texture == 0u) {
        return bh_wv2_step(view, "web texture", E_OUTOFMEMORY);
    }
    BhWgc capture = {0};
    HRESULT result = bh_wv2_open_capture(view, &capture);
    if (FAILED(result)) {
        bh_wgc_stop(&capture);
        return bh_wv2_step(view, "graphics capture", result);
    }
    bh_wv2_swap_capture(view, &capture);
    return true;
}

static bool bh_wv2_resume_capture(BhWv2View *view) {
    BhWgc capture = {0};
    KillTimer(view->window, BH_WV2_CAPTURE_TIMER);
    if (!bh_wgc_settle(&capture, &view->capture_retry, bh_wv2_open_capture(view, &capture))) {
        SetTimer(view->window, BH_WV2_CAPTURE_TIMER, (UINT)(view->capture_retry.backoff_ns / 1000000u), NULL);
        return false;
    }
    bh_wv2_swap_capture(view, &capture);
    bh_wgc_stop(&capture);
    return true;
}

static void bh_wv2_release_texture(BhWv2View *view) {
    bh_gfx_release(atomic_exchange_explicit(&view->texture, 0u, memory_order_acq_rel));
}

static bool bh_wv2_copy_frame(BhWv2View *view, void *frame) {
    ID3D11Texture2D *source = NULL;
    BhSizeInt32 content = {0, 0};
    uint64_t texture = atomic_load_explicit(&view->texture, memory_order_acquire);
    bool copied = false;
    if (SUCCEEDED(bh_wgc_frame_texture(frame, &source, &content))) {
        D3D11_TEXTURE2D_DESC desc;
        ID3D11Texture2D_GetDesc(source, &desc);
        D3D11_BOX box = {0, 0, 0, desc.Width < view->width ? desc.Width : view->width,
                         desc.Height < view->height ? desc.Height : view->height, 1};
        bh_gfx_lock();
        ID3D11Texture2D *destination = bh_gfx_context() != NULL ? bh_gfx_texture_of(texture) : NULL;
        if (destination != NULL) {
            ID3D11DeviceContext_CopySubresourceRegion(bh_gfx_context(), (ID3D11Resource *)destination, 0, 0, 0, 0,
                                                      (ID3D11Resource *)source, 0, &box);
            copied = true;
        }
        bh_gfx_unlock();
        if (copied) {
            atomic_store_explicit(&view->painted, true, memory_order_release);
            bh_web_publish_texture(view->id, texture, view->width, view->height, bh_now_ns());
        }
    }
    BH_RELEASE(source);
    return copied;
}

static void bh_wv2_return_frames(void **frames, uint32_t count) {
    if (count == 0u) {
        return;
    }
    bh_gfx_lock();
    if (bh_gfx_context() != NULL) {
        ID3D11DeviceContext_Flush(bh_gfx_context());
    }
    bh_gfx_unlock();
    for (uint32_t i = 0; i < count; ++i) {
        bh_wgc_close_frame(&frames[i]);
    }
}

static void *bh_wv2_publish_latest_locked(BhWv2View *view) {
    void *latest = view->capture.session != NULL ? bh_wgc_latest_frame(&view->capture) : NULL;
    if (latest != NULL && !bh_wv2_copy_frame(view, latest)) {
        bh_wgc_close_frame(&latest);
    }
    return latest;
}

static void bh_wv2_return_copied_frames(void) {
    AcquireSRWLockExclusive(&g_wv2_copied_lock);
    bh_wv2_return_frames(g_wv2_copied_frames, g_wv2_copied_count);
    g_wv2_copied_count = 0u;
    ReleaseSRWLockExclusive(&g_wv2_copied_lock);
}

static void bh_wv2_defer_return(void *frame) {
    AcquireSRWLockExclusive(&g_wv2_copied_lock);
    if (g_wv2_copied_count == BH_MAX_SOURCES) {
        bh_wv2_return_frames(g_wv2_copied_frames, g_wv2_copied_count);
        g_wv2_copied_count = 0u;
    }
    g_wv2_copied_frames[g_wv2_copied_count++] = frame;
    ReleaseSRWLockExclusive(&g_wv2_copied_lock);
}

static wchar_t *bh_wv2_wide(const uint8_t *text, size_t len) {
    if (len > INT_MAX) {
        return NULL;
    }
    int wanted = text != NULL && len > 0u ? MultiByteToWideChar(CP_UTF8, 0, (const char *)text, (int)len, NULL, 0) : 0;
    wchar_t *wide = (wchar_t *)calloc((size_t)wanted + 1u, sizeof(wchar_t));
    if (wide != NULL && wanted > 0) {
        MultiByteToWideChar(CP_UTF8, 0, (const char *)text, (int)len, wide, wanted);
    }
    return wide;
}

static size_t bh_wv2_json_escape(const wchar_t *text, wchar_t *out) {
    size_t used = 0u;
    for (; *text != L'\0'; ++text) {
        wchar_t unit = *text;
        if (unit == L'"' || unit == L'\\') {
            out[used++] = L'\\';
            out[used++] = unit;
        } else if (unit < 0x20 || unit == 0x2028 || unit == 0x2029) {
            used += (size_t)swprintf(out + used, 7u, L"\\u%04x", (unsigned)unit);
        } else {
            out[used++] = unit;
        }
    }
    out[used] = L'\0';
    return used;
}

static wchar_t *bh_wv2_wrap(const wchar_t *prefix, const wchar_t *text, const wchar_t *suffix) {
    size_t cap = wcslen(prefix) + wcslen(text) * 6u + wcslen(suffix) + 1u;
    wchar_t *out = (wchar_t *)calloc(cap, sizeof(wchar_t));
    if (out != NULL) {
        size_t used = wcslen(prefix);
        memcpy(out, prefix, used * sizeof(wchar_t));
        used += bh_wv2_json_escape(text, out + used);
        memcpy(out + used, suffix, (wcslen(suffix) + 1u) * sizeof(wchar_t));
    }
    return out;
}

static void bh_wv2_execute(const BhWv2View *view, const wchar_t *script) {
    if (script != NULL && view->webview != NULL) {
        ((BhMethodTextHandler)bh_com_method(view->webview, BH_SLOT_WEBVIEW_EXECUTE_SCRIPT))(view->webview, script, NULL);
    }
}

static void bh_wv2_apply_css(const BhWv2View *view) {
    if (view->css == NULL) {
        return;
    }
    wchar_t *script = bh_wv2_wrap(L"(()=>{let s=document.getElementById('bobs-css');if(!s){s=document.createElement('style');"
                                  L"s.id='bobs-css';document.documentElement.appendChild(s);}s.textContent=\"",
                                  view->css, L"\";})()");
    bh_wv2_execute(view, script);
    free(script);
}

static HRESULT bh_wv2_devtools(const BhWv2View *view, const wchar_t *method, const wchar_t *parameters, BhWv2Handler *handler) {
    return ((BhMethodDevTools)bh_com_method(view->webview, BH_SLOT_WEBVIEW_CALL_DEVTOOLS))(view->webview, method, parameters,
                                                                                          handler);
}

static void bh_wv2_expect_paint(BhWv2View *view, BhWv2Paint paint, UINT timeout_ms) {
    view->paint = paint;
    SetTimer(view->window, BH_WV2_PAINT_TIMER, timeout_ms, NULL);
}

static void bh_wv2_forget_paint(BhWv2View *view) {
    view->navigation += 1u;
    view->paint = BH_WV2_PAINT_SETTLED;
    atomic_store_explicit(&view->awaited_navigation, 0u, memory_order_release);
    KillTimer(view->window, BH_WV2_PAINT_TIMER);
}

static void bh_wv2_set_opacity(BhWv2View *view, float opacity) {
    view->recomposed = opacity == BH_WV2_RECOMPOSE_OPACITY;
    ((BhMethodFloat)bh_com_method(view->visual, BH_SLOT_VISUAL_PUT_OPACITY))(view->visual, opacity);
}

static void bh_wv2_await_painted_frame(BhWv2View *view) {
    AcquireSRWLockExclusive(&view->capture_lock);
    void *frame = bh_wv2_publish_latest_locked(view);
    ReleaseSRWLockExclusive(&view->capture_lock);
    bh_wv2_set_opacity(view, BH_WV2_RECOMPOSE_OPACITY);
    atomic_store_explicit(&view->awaited_navigation, view->navigation, memory_order_release);
    bh_wv2_return_frames(&frame, frame != NULL ? 1u : 0u);
    bh_wv2_expect_paint(view, BH_WV2_PAINT_AWAITS_FRAME, BH_WV2_PAINT_FRAME_TIMEOUT_MS);
}

static void bh_wv2_request_paint(BhWv2View *view) {
    bh_wv2_set_opacity(view, BH_WV2_SETTLED_OPACITY);
    view->navigation += 1u;
    atomic_store_explicit(&view->awaited_navigation, 0u, memory_order_release);
    bh_wv2_expect_paint(view, BH_WV2_PAINT_AWAITS_CALLBACK, BH_WV2_PAINT_CALLBACK_TIMEOUT_MS);
    BhWv2Handler *handler = bh_wv2_handler(&bh_wv2_painted_table, &bh_iid_devtools_completed, view);
    HRESULT requested = E_OUTOFMEMORY;
    if (handler != NULL) {
        requested = bh_wv2_devtools(
            view, L"Runtime.evaluate",
            L"{\"expression\":\"new Promise(done=>requestAnimationFrame(()=>requestAnimationFrame(()=>done(1))))\","
            L"\"awaitPromise\":true,\"returnByValue\":true}",
            handler);
        bh_wv2_handler_release(handler);
    }
    if (FAILED(requested)) {
        bh_wv2_await_painted_frame(view);
    }
}

static void bh_wv2_settle_paint(BhWv2View *view) {
    KillTimer(view->window, BH_WV2_PAINT_TIMER);
    if (view->paint == BH_WV2_PAINT_SETTLED || view->suspended) {
        return;
    }
    atomic_store_explicit(&view->awaited_navigation, 0u, memory_order_release);
    view->paint = BH_WV2_PAINT_SETTLED;
    bh_wv2_set_opacity(view, BH_WV2_SETTLED_OPACITY);
    bh_wv2_emit(view, BH_WEB_STATE_READY);
}

static void bh_wv2_recompose(BhWv2View *view) {
    if (view->paint == BH_WV2_PAINT_SETTLED && !view->suspended) {
        bh_wv2_set_opacity(view, view->recomposed ? BH_WV2_SETTLED_OPACITY : BH_WV2_RECOMPOSE_OPACITY);
    }
}

static void bh_wv2_mouse(const BhWv2View *view, const BhInput *input) {
    static const int down_kinds[] = {0x0201, 0x0204, 0x0207};
    static const int up_kinds[] = {0x0202, 0x0205, 0x0208};
    static const int button_keys[] = {0x1, 0x2, 0x10};
    uint32_t button = input->key < 3u ? input->key : 0u;
    int keys = ((input->mods & 1u) != 0u ? 0x4 : 0) | ((input->mods & 2u) != 0u ? 0x8 : 0);
    int kind = 0x0200;
    UINT32 data = 0u;
    if (input->kind == BH_WEB_INPUT_DOWN) {
        kind = down_kinds[button];
        keys |= button_keys[button];
    } else if (input->kind == BH_WEB_INPUT_UP) {
        kind = up_kinds[button];
    } else if (input->kind == BH_WEB_INPUT_WHEEL) {
        kind = 0x020A;
        data = (UINT32)(int32_t)(input->dy * 120.0f);
    }
    POINT point = {(LONG)input->x, (LONG)input->y};
    ((BhMethodMouse)bh_com_method(view->composition, BH_SLOT_COMPOSITION_SEND_MOUSE_INPUT))(view->composition, kind, keys, data,
                                                                                           point);
}

static void bh_wv2_keyboard(const BhWv2View *view, const BhInput *input) {
    wchar_t parameters[128];
    if (input->kind == BH_WEB_INPUT_CHAR) {
        uint32_t code = input->text_utf32;
        if (code >= 0x10000u) {
            code -= 0x10000u;
            swprintf(parameters, 128u, L"{\"text\":\"\\u%04x\\u%04x\"}", (unsigned)(0xd800u + (code >> 10)),
                     (unsigned)(0xdc00u + (code & 0x3ffu)));
        } else {
            swprintf(parameters, 128u, L"{\"text\":\"\\u%04x\"}", (unsigned)code);
        }
        bh_wv2_devtools(view, L"Input.insertText", parameters, NULL);
        return;
    }
    swprintf(parameters, 128u, L"{\"type\":\"%ls\",\"windowsVirtualKeyCode\":%u,\"modifiers\":%u}",
             input->kind == BH_WEB_INPUT_KEY_DOWN ? L"rawKeyDown" : L"keyUp", (unsigned)input->key,
             (unsigned)(((input->mods & 1u) != 0u ? 8u : 0u) | ((input->mods & 2u) != 0u ? 2u : 0u)));
    bh_wv2_devtools(view, L"Input.dispatchKeyEvent", parameters, NULL);
}

static void bh_wv2_probe_alpha(BhWv2View *view) {
    AcquireSRWLockExclusive(&view->capture_lock);
    void *frame = bh_wv2_publish_latest_locked(view);
    ReleaseSRWLockExclusive(&view->capture_lock);
    bh_wv2_return_frames(&frame, frame != NULL ? 1u : 0u);
    size_t count = (size_t)view->width * view->height;
    uint64_t texture = atomic_load_explicit(&view->texture, memory_order_acquire);
    bool painted = atomic_load_explicit(&view->painted, memory_order_acquire);
    uint32_t *texels = painted ? (uint32_t *)malloc(count * sizeof(uint32_t)) : NULL;
    if (texels != NULL && bh_gfx_read_texels(texture, 0u, 0u, view->width, view->height, texels)) {
        uint64_t counts[2] = {0u, 0u};
        for (size_t i = 0; i < count; ++i) {
            uint32_t alpha = texels[i] >> 24;
            counts[0] += alpha == 0u ? 1u : 0u;
            counts[1] += alpha > 0u && alpha < 255u ? 1u : 0u;
        }
        bh_web_on_event((void *)(uintptr_t)BH_ENGINE_CHROME, view->id, BH_EV_WEB_STATE, BH_WEB_STATE_ALPHA,
                        (const uint8_t *)counts, sizeof(counts));
    }
    free(texels);
}

static bool bh_wv2_flag(const wchar_t *text) {
    return text != NULL && text[0] != L'\0' && text[0] != L'0' && text[0] != L'f';
}

static void bh_wv2_apply(BhWv2View *view, BhWv2Command *command) {
    if (command->is_input) {
        if (command->input.kind <= BH_WEB_INPUT_WHEEL) {
            bh_wv2_mouse(view, &command->input);
        } else {
            bh_wv2_keyboard(view, &command->input);
        }
        return;
    }
    const wchar_t *text = command->text != NULL ? command->text : L"";
    void *mutable_view = NULL;
    switch (command->op) {
        case BH_WEB_CMD_RELOAD:
            bh_wv2_forget_paint(view);
            ((BhMethod)bh_com_method(view->webview, BH_SLOT_WEBVIEW_RELOAD))(view->webview);
            break;
        case BH_WEB_CMD_NAVIGATE:
            bh_wv2_forget_paint(view);
            ((BhMethodText)bh_com_method(view->webview, BH_SLOT_WEBVIEW_NAVIGATE))(view->webview, text);
            break;
        case BH_WEB_CMD_SET_CSS:
            free(view->css);
            view->css = command->text;
            command->text = NULL;
            bh_wv2_apply_css(view);
            break;
        case BH_WEB_CMD_EVAL_JS:
            bh_wv2_execute(view, text);
            break;
        case BH_WEB_CMD_SET_MUTED:
            if (SUCCEEDED(bh_com_query(view->webview, &bh_iid_webview8, &mutable_view))) {
                ((BhMethodBool)bh_com_method(mutable_view, BH_SLOT_WEBVIEW8_PUT_IS_MUTED))(mutable_view, bh_wv2_flag(text));
                bh_com_release(&mutable_view);
            }
            break;
        case BH_WEB_CMD_SET_SUSPENDED:
            view->suspended = bh_wv2_flag(text);
            ((BhMethodBool)bh_com_method(view->controller, BH_SLOT_CONTROLLER_PUT_IS_VISIBLE))(view->controller,
                                                                                              !view->suspended);
            if (view->suspended) {
                KillTimer(view->window, BH_WV2_CAPTURE_TIMER);
                bh_wv2_stop_capture(view);
                view->capture_retry = (BhWgcRetry){0};
                bh_wv2_emit(view, BH_WEB_STATE_SUSPENDED);
            } else if (!bh_wv2_capturing(view) && !bh_wv2_resume_capture(view)) {
                bh_wv2_forget_paint(view);
                bh_wv2_emit(view, BH_WEB_STATE_FAILED);
            } else if (view->paint != BH_WV2_PAINT_SETTLED) {
                bh_wv2_request_paint(view);
            }
            break;
        case BH_WEB_CMD_PROBE_ALPHA:
            bh_wv2_probe_alpha(view);
            break;
        default:
            break;
    }
}

static void bh_wv2_command_free(BhWv2Command *command) {
    free(command->text);
    free(command);
}

static void bh_wv2_signal(BhWv2View *view, UINT message, WPARAM value) {
    if (message == BH_WV2_RECOMPOSE_MESSAGE) {
        bh_wv2_recompose(view);
    } else if (message == BH_WV2_PRESENTED_MESSAGE) {
        if (view->paint == BH_WV2_PAINT_AWAITS_FRAME && value == view->navigation) {
            bh_wv2_settle_paint(view);
        }
    } else if (value == BH_WV2_PAINT_TIMER) {
        bh_wv2_settle_paint(view);
    } else if (value == BH_WV2_CAPTURE_TIMER && !view->suspended && !bh_wv2_capturing(view)) {
        bh_wv2_resume_capture(view);
    }
}

static LRESULT CALLBACK bh_wv2_window_procedure(HWND window, UINT message, WPARAM wide, LPARAM narrow) {
    if (message == BH_WV2_COMMAND_MESSAGE) {
        BhWv2View *view = (BhWv2View *)GetWindowLongPtrW(window, GWLP_USERDATA);
        BhWv2Command *command = (BhWv2Command *)narrow;
        if (view != NULL && view->webview != NULL && !view->closing) {
            bh_wv2_apply(view, command);
        }
        bh_wv2_command_free(command);
        return 0;
    }
    if (message == BH_WV2_PRESENTED_MESSAGE || message == BH_WV2_RECOMPOSE_MESSAGE || message == WM_TIMER) {
        BhWv2View *view = (BhWv2View *)GetWindowLongPtrW(window, GWLP_USERDATA);
        if (view != NULL && view->webview != NULL && !view->closing) {
            bh_wv2_signal(view, message, wide);
        }
        return 0;
    }
    return DefWindowProcW(window, message, wide, narrow);
}

static bool bh_wv2_create_window(BhWv2View *view) {
    WNDCLASSEXW window_class = {0};
    window_class.cbSize = sizeof(window_class);
    window_class.lpfnWndProc = bh_wv2_window_procedure;
    window_class.hInstance = GetModuleHandleW(NULL);
    window_class.lpszClassName = BH_WV2_WINDOW_CLASS;
    RegisterClassExW(&window_class);
    HWND window = CreateWindowExW(0, BH_WV2_WINDOW_CLASS, L"", 0, 0, 0, 0, 0, HWND_MESSAGE, NULL, window_class.hInstance, NULL);
    if (window == NULL) {
        return bh_wv2_step(view, "message window", HRESULT_FROM_WIN32(GetLastError()));
    }
    SetWindowLongPtrW(window, GWLP_USERDATA, (LONG_PTR)view);
    AcquireSRWLockExclusive(&g_wv2_lock);
    view->window = window;
    ReleaseSRWLockExclusive(&g_wv2_lock);
    return true;
}

static void bh_wv2_destroy_window(HWND window) {
    if (window == NULL) {
        return;
    }
    MSG message;
    while (PeekMessageW(&message, window, BH_WV2_COMMAND_MESSAGE, BH_WV2_COMMAND_MESSAGE, PM_REMOVE)) {
        bh_wv2_command_free((BhWv2Command *)message.lParam);
    }
    DestroyWindow(window);
}

static void bh_wv2_close_queue(BhWv2View *view) {
    void *operation = NULL;
    void *information = NULL;
    if (view->queue_controller != NULL &&
        SUCCEEDED(((BhMethodGet)bh_com_method(view->queue_controller, BH_SLOT_QUEUE_CONTROLLER_SHUTDOWN))(view->queue_controller,
                                                                                                         &operation)) &&
        operation != NULL && SUCCEEDED(bh_com_query(operation, &bh_iid_async_info, &information))) {
        ULONGLONG deadline = GetTickCount64() + BH_WV2_QUEUE_TIMEOUT_MS;
        for (;;) {
            int status = BH_ASYNC_STATUS_STARTED;
            bh_wv2_pump();
            if (FAILED(((BhMethodGetInt)bh_com_method(information, BH_SLOT_ASYNC_INFO_GET_STATUS))(information, &status)) ||
                status != BH_ASYNC_STATUS_STARTED || GetTickCount64() >= deadline) {
                break;
            }
            MsgWaitForMultipleObjects(0, NULL, FALSE, 10u, QS_ALLINPUT);
        }
    }
    bh_com_release(&information);
    bh_com_release(&operation);
    bh_com_release(&view->queue_controller);
}

static void bh_wv2_teardown(BhWv2View *view) {
    view->closing = true;
    AcquireSRWLockExclusive(&g_wv2_lock);
    HWND window = view->window;
    view->window = NULL;
    ReleaseSRWLockExclusive(&g_wv2_lock);
    bh_wv2_unsubscribe(view, BH_SLOT_WEBVIEW_REMOVE_NAVIGATION_COMPLETED, &view->navigation_token);
    bh_wv2_unsubscribe(view, BH_SLOT_WEBVIEW_REMOVE_PROCESS_FAILED, &view->process_token);
    bh_wv2_stop_capture(view);
    if (view->controller != NULL) {
        ((BhMethod)bh_com_method(view->controller, BH_SLOT_CONTROLLER_CLOSE))(view->controller);
    }
    bh_com_release(&view->webview);
    bh_com_release(&view->controller);
    bh_com_release(&view->composition);
    bh_com_release(&view->environment);
    bh_com_release(&view->visual);
    bh_com_release(&view->root_visual);
    bh_com_close(&view->compositor);
    bh_wv2_destroy_window(window);
    bh_wv2_close_queue(view);
    bh_wv2_pump();
    bh_wv2_release_texture(view);
}

static void bh_wv2_release(BhWv2View *view) {
    if (atomic_fetch_sub_explicit(&view->owners, 1, memory_order_acq_rel) != 1) {
        return;
    }
    if (view->ready != NULL) {
        CloseHandle(view->ready);
    }
    if (view->stop != NULL) {
        CloseHandle(view->stop);
    }
    if (view->finished != NULL) {
        CloseHandle(view->finished);
    }
    BH_RELEASE(view->device);
    free(view->url);
    free(view->css);
    free(view);
    atomic_fetch_sub_explicit(&g_wv2_live_views, 1, memory_order_acq_rel);
}

static void bh_wv2_worker_finished(void) {
    AcquireSRWLockExclusive(&g_wv2_lock);
    g_wv2_workers -= 1u;
    ReleaseSRWLockExclusive(&g_wv2_lock);
    WakeAllConditionVariable(&g_wv2_worker_ended);
}

static bool bh_wv2_await_workers(DWORD timeout_ms) {
    ULONGLONG deadline = GetTickCount64() + timeout_ms;
    AcquireSRWLockExclusive(&g_wv2_lock);
    while (g_wv2_workers != 0u) {
        ULONGLONG now = GetTickCount64();
        if (now >= deadline || !SleepConditionVariableSRW(&g_wv2_worker_ended, &g_wv2_lock, (DWORD)(deadline - now), 0u)) {
            break;
        }
    }
    bool idle = g_wv2_workers == 0u;
    ReleaseSRWLockExclusive(&g_wv2_lock);
    return idle;
}

static unsigned __stdcall bh_wv2_thread(void *argument) {
    BhWv2View *view = (BhWv2View *)argument;
    if (WaitForSingleObject(view->stop, 0u) == WAIT_OBJECT_0) {
        view->opened = false;
        SetEvent(view->ready);
        SetEvent(view->finished);
        bh_wv2_release(view);
        bh_wv2_worker_finished();
        return 0u;
    }
    SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    HRESULT apartment = g_winrt.initialize(0);
    view->opened = WaitForSingleObject(view->stop, 0u) != WAIT_OBJECT_0 && bh_wv2_step(view, "WinRT apartment", apartment) &&
                   bh_wv2_create_visual(view) && bh_wv2_create_window(view) &&
                   WaitForSingleObject(view->stop, 0u) != WAIT_OBJECT_0 && bh_wv2_create_environment(view) &&
                   bh_wv2_create_controller(view) && bh_wv2_configure(view) && bh_wv2_start_capture(view);
    bool running = view->opened;
    if (running) {
        bh_wv2_emit(view, BH_WEB_STATE_LOADING);
        ((BhMethodText)bh_com_method(view->webview, BH_SLOT_WEBVIEW_NAVIGATE))(view->webview, view->url);
    }
    SetEvent(view->ready);
    while (running) {
        bh_wv2_pump();
        running = MsgWaitForMultipleObjectsEx(1u, &view->stop, INFINITE, QS_ALLINPUT, MWMO_INPUTAVAILABLE) == WAIT_OBJECT_0 + 1u;
    }
    bh_wv2_teardown(view);
    if (SUCCEEDED(apartment)) {
        g_winrt.uninitialize();
    }
    SetEvent(view->finished);
    bh_wv2_release(view);
    bh_wv2_worker_finished();
    return 0u;
}

static BhWv2View *bh_wv2_find_locked(uint64_t id) {
    for (uint32_t i = 0; i < BH_MAX_SOURCES; ++i) {
        if (g_wv2_views[i] != NULL && g_wv2_views[i]->id == id) {
            return g_wv2_views[i];
        }
    }
    return NULL;
}

static BhWv2View *bh_wv2_take_closing_locked(uint32_t index) {
    BhWv2View *view = g_wv2_closing[index];
    g_wv2_closing_count -= 1u;
    memmove(&g_wv2_closing[index], &g_wv2_closing[index + 1u], (g_wv2_closing_count - index) * sizeof(g_wv2_closing[0]));
    return view;
}

static void bh_wv2_reap_closed(void) {
    BhWv2View *finished[BH_WV2_PENDING_CLOSES];
    uint32_t count = 0u;
    AcquireSRWLockExclusive(&g_wv2_lock);
    for (uint32_t i = g_wv2_closing_count; i > 0u; --i) {
        if (WaitForSingleObject(g_wv2_closing[i - 1u]->finished, 0u) == WAIT_OBJECT_0) {
            finished[count++] = bh_wv2_take_closing_locked(i - 1u);
        }
    }
    ReleaseSRWLockExclusive(&g_wv2_lock);
    for (uint32_t i = 0; i < count; ++i) {
        bh_wv2_release(finished[i]);
    }
}

static void bh_wv2_join(BhWv2View **views, uint32_t count) {
    ULONGLONG deadline = GetTickCount64() + BH_WV2_CLOSE_TIMEOUT_MS;
    for (uint32_t first = 0u; first < count; first += MAXIMUM_WAIT_OBJECTS) {
        HANDLE finished[MAXIMUM_WAIT_OBJECTS];
        DWORD waiting = count - first < MAXIMUM_WAIT_OBJECTS ? count - first : MAXIMUM_WAIT_OBJECTS;
        for (DWORD i = 0u; i < waiting; ++i) {
            finished[i] = views[first + i]->finished;
        }
        ULONGLONG now = GetTickCount64();
        WaitForMultipleObjects(waiting, finished, TRUE, now < deadline ? (DWORD)(deadline - now) : 0u);
    }
    for (uint32_t i = 0; i < count; ++i) {
        bh_wv2_release(views[i]);
    }
}

static void bh_webview2_close(uint64_t id) {
    BhWv2View *view = NULL;
    BhWv2View *oldest = NULL;
    bh_wv2_reap_closed();
    AcquireSRWLockExclusive(&g_wv2_lock);
    for (uint32_t i = 0; i < BH_MAX_SOURCES; ++i) {
        if (g_wv2_views[i] != NULL && g_wv2_views[i]->id == id) {
            view = g_wv2_views[i];
            g_wv2_views[i] = NULL;
        }
    }
    if (view != NULL) {
        SetEvent(view->stop);
        oldest = g_wv2_closing_count == BH_WV2_PENDING_CLOSES ? bh_wv2_take_closing_locked(0u) : NULL;
        g_wv2_closing[g_wv2_closing_count++] = view;
        atomic_fetch_add_explicit(&view->owners, 1, memory_order_relaxed);
    }
    ReleaseSRWLockExclusive(&g_wv2_lock);
    if (view != NULL) {
        bh_wv2_release_texture(view);
        bh_wv2_release(view);
    }
    if (oldest != NULL) {
        bh_wv2_join(&oldest, 1u);
    }
}

static void bh_wv2_abandon(BhWv2View *view, uint64_t id) {
    SetEvent(view->finished);
    bh_wv2_release(view);
    bh_wv2_worker_finished();
    bh_webview2_close(id);
    bh_wv2_release(view);
}

static uint64_t bh_webview2_open(const BhWebDesc *desc, const uint8_t *url, size_t url_len) {
    bh_wv2_reap_closed();
    if (url_len > INT_MAX) {
        bh_common_set_error("web address is too long");
        return 0u;
    }
    if (!bh_gfx_ensure_device()) {
        return 0u;
    }
    if (desc->w > D3D11_REQ_TEXTURE2D_U_OR_V_DIMENSION || desc->h > D3D11_REQ_TEXTURE2D_U_OR_V_DIMENSION) {
        bh_common_set_error("web source is larger than the GPU supports");
        return 0u;
    }
    BhWv2View *view = (BhWv2View *)calloc(1, sizeof(BhWv2View));
    if (view == NULL) {
        return 0u;
    }
    atomic_store_explicit(&view->owners, 1, memory_order_relaxed);
    InitializeSRWLock(&view->capture_lock);
    atomic_fetch_add_explicit(&g_wv2_live_views, 1, memory_order_relaxed);
    bh_gfx_lock();
    view->device = bh_gfx_device();
    if (view->device != NULL) {
        ID3D11Device_AddRef(view->device);
    }
    bh_gfx_unlock();
    view->width = desc->w;
    view->height = desc->h;
    view->fps = desc->fps == 0u ? BH_WV2_DEFAULT_FPS : desc->fps > BH_WV2_MAX_FPS ? BH_WV2_MAX_FPS : desc->fps;
    view->url = url_len > 0u ? bh_wv2_wide(url, url_len) : _wcsdup(L"about:blank");
    view->ready = CreateEventW(NULL, TRUE, FALSE, NULL);
    view->stop = CreateEventW(NULL, TRUE, FALSE, NULL);
    view->finished = CreateEventW(NULL, TRUE, FALSE, NULL);
    bool complete = view->device != NULL && view->url != NULL && view->ready != NULL && view->stop != NULL && view->finished != NULL;
    uint64_t id = 0u;
    AcquireSRWLockExclusive(&g_wv2_lock);
    for (uint32_t i = 0; i < BH_MAX_SOURCES && complete; ++i) {
        if (g_wv2_views[i] == NULL) {
            id = ++g_wv2_next_id;
            view->id = id;
            atomic_store_explicit(&view->owners, 3, memory_order_relaxed);
            g_wv2_workers += 1u;
            g_wv2_views[i] = view;
            break;
        }
    }
    ReleaseSRWLockExclusive(&g_wv2_lock);
    if (id == 0u) {
        bh_common_set_error("no free web view slot");
        bh_wv2_release(view);
        return 0u;
    }
    if (!bh_web_bind_opening(BH_ENGINE_CHROME, id)) {
        bh_wv2_abandon(view, id);
        bh_common_set_error("web source was closed while it was opening");
        return 0u;
    }
    if (WaitForSingleObject(view->stop, 0u) == WAIT_OBJECT_0) {
        bh_wv2_abandon(view, id);
        bh_common_set_error("web source was closed while it was opening");
        return 0u;
    }
    HANDLE thread = (HANDLE)_beginthreadex(NULL, 0, bh_wv2_thread, view, 0, NULL);
    if (thread == NULL) {
        bh_wv2_abandon(view, id);
        bh_common_set_error("web view thread could not start");
        return 0u;
    }
    CloseHandle(thread);
    bool answered = WaitForSingleObject(view->ready, BH_WV2_OPEN_TIMEOUT_MS) == WAIT_OBJECT_0;
    bool opened = answered && view->opened;
    if (!opened) {
        char message[BH_ERROR_BUF_CAP];
        snprintf(message, sizeof(message), "WebView2 %s failed: 0x%08lx", answered ? view->stage : "open (timeout)",
                 answered ? (unsigned long)view->status : (unsigned long)HRESULT_FROM_WIN32(ERROR_TIMEOUT));
        bh_webview2_close(id);
        bh_wv2_release(view);
        bh_common_set_error(message);
        return 0u;
    }
    bh_wv2_release(view);
    return id;
}

static BhWv2View *bh_wv2_retain(uint64_t id) {
    AcquireSRWLockShared(&g_wv2_lock);
    BhWv2View *view = bh_wv2_find_locked(id);
    if (view != NULL) {
        atomic_fetch_add_explicit(&view->owners, 1, memory_order_relaxed);
    }
    ReleaseSRWLockShared(&g_wv2_lock);
    return view;
}

static void bh_wv2_notify(const BhWv2View *view, UINT message, uint64_t value) {
    AcquireSRWLockShared(&g_wv2_lock);
    if (view->window != NULL) {
        PostMessageW(view->window, message, (WPARAM)value, 0);
    }
    ReleaseSRWLockShared(&g_wv2_lock);
}

static bool bh_wv2_unparked_locked(BhWv2View *view, uint64_t target_ns) {
    bool late = view->last_tick_ns != 0u && target_ns > view->last_tick_ns + BH_WV2_TICK_GAP_NS;
    bool unparked = view->ticked_late && !late;
    view->ticked_late = late;
    view->last_tick_ns = target_ns;
    return unparked;
}

static bool bh_wv2_frame_due_locked(const BhWv2View *view, uint64_t target_ns) {
    uint64_t tolerance_ns = 1000000000ull / view->fps / 4u;
    return target_ns + tolerance_ns >= view->next_frame_ns;
}

static void bh_wv2_schedule_frame_locked(BhWv2View *view, uint64_t target_ns) {
    uint64_t period_ns = 1000000000ull / view->fps;
    uint64_t next_ns = view->next_frame_ns + period_ns;
    view->next_frame_ns = next_ns > target_ns ? next_ns : target_ns + period_ns;
}

static uint32_t bh_webview2_tick(uint64_t id, uint64_t target_ns) {
    BhWv2View *view = bh_wv2_retain(id);
    if (view == NULL) {
        return 0u;
    }
    void *frame = NULL;
    uint64_t awaited = 0u;
    bool unparked = false;
    if (TryAcquireSRWLockExclusive(&view->capture_lock)) {
        if (view->capture.session != NULL) {
            awaited = atomic_load_explicit(&view->awaited_navigation, memory_order_acquire);
            unparked = bh_wv2_unparked_locked(view, target_ns);
            frame = bh_wv2_frame_due_locked(view, target_ns) ? bh_wv2_publish_latest_locked(view) : NULL;
        }
        if (frame != NULL) {
            bh_wv2_schedule_frame_locked(view, target_ns);
        }
        ReleaseSRWLockExclusive(&view->capture_lock);
    }
    if (frame != NULL) {
        bh_wv2_defer_return(frame);
    }
    uint64_t presented = awaited;
    if (frame != NULL && awaited != 0u &&
        atomic_compare_exchange_strong_explicit(&view->awaited_navigation, &awaited, 0u, memory_order_acq_rel,
                                                memory_order_acquire)) {
        bh_wv2_notify(view, BH_WV2_PRESENTED_MESSAGE, presented);
    }
    if (unparked) {
        bh_wv2_notify(view, BH_WV2_RECOMPOSE_MESSAGE, 0u);
    }
    bh_wv2_release(view);
    return frame != NULL ? 1u : 0u;
}

static uint32_t bh_wv2_post(uint64_t id, BhWv2Command *command) {
    uint32_t posted = 0u;
    AcquireSRWLockShared(&g_wv2_lock);
    BhWv2View *view = bh_wv2_find_locked(id);
    if (view != NULL && view->window != NULL &&
        PostMessageW(view->window, BH_WV2_COMMAND_MESSAGE, 0, (LPARAM)command)) {
        posted = 1u;
    }
    ReleaseSRWLockShared(&g_wv2_lock);
    if (posted == 0u) {
        bh_wv2_command_free(command);
    }
    return posted;
}

static uint32_t bh_webview2_command(uint64_t id, uint32_t op, const uint8_t *arg, size_t len) {
    if (op < BH_WEB_CMD_RELOAD || op > BH_WEB_CMD_PROBE_ALPHA) {
        return 0u;
    }
    BhWv2Command *command = (BhWv2Command *)calloc(1, sizeof(BhWv2Command));
    if (command == NULL) {
        return 0u;
    }
    command->op = op;
    command->text = bh_wv2_wide(arg, len);
    if (command->text == NULL) {
        bh_wv2_command_free(command);
        return 0u;
    }
    return bh_wv2_post(id, command);
}

static uint32_t bh_webview2_input(uint64_t id, const BhInput *event) {
    if (event->kind < BH_WEB_INPUT_MOVE || event->kind > BH_WEB_INPUT_CHAR) {
        return 0u;
    }
    BhWv2Command *command = (BhWv2Command *)calloc(1, sizeof(BhWv2Command));
    if (command == NULL) {
        return 0u;
    }
    command->is_input = true;
    command->input = *event;
    return bh_wv2_post(id, command);
}

static void bh_webview2_shutdown(void) {
    BhWv2View *views[BH_MAX_SOURCES + BH_WV2_PENDING_CLOSES];
    uint32_t count = 0u;
    AcquireSRWLockExclusive(&g_wv2_lock);
    for (uint32_t i = 0; i < BH_MAX_SOURCES; ++i) {
        if (g_wv2_views[i] != NULL) {
            SetEvent(g_wv2_views[i]->stop);
            views[count++] = g_wv2_views[i];
            g_wv2_views[i] = NULL;
        }
    }
    for (uint32_t i = 0; i < g_wv2_closing_count; ++i) {
        views[count++] = g_wv2_closing[i];
    }
    g_wv2_closing_count = 0u;
    ReleaseSRWLockExclusive(&g_wv2_lock);
    bh_wv2_return_copied_frames();
    bh_wv2_join(views, count);
    bh_wv2_await_workers(BH_WV2_SHUTDOWN_TIMEOUT_MS);
    bh_wv2_return_copied_frames();
}

static FARPROC bh_wv2_symbol(const wchar_t *library, const char *name) {
    HMODULE module = LoadLibraryExW(library, NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
    return module != NULL ? GetProcAddress(module, name) : NULL;
}

static bool bh_wv2_load_winrt(void) {
    g_winrt.initialize = (BhRoInitialize)(void *)bh_wv2_symbol(L"combase.dll", "RoInitialize");
    g_winrt.uninitialize = (BhRoUninitialize)(void *)bh_wv2_symbol(L"combase.dll", "RoUninitialize");
    g_winrt.activate = (BhRoActivateInstance)(void *)bh_wv2_symbol(L"combase.dll", "RoActivateInstance");
    g_winrt.create_string = (BhWindowsCreateString)(void *)bh_wv2_symbol(L"combase.dll", "WindowsCreateString");
    g_winrt.delete_string = (BhWindowsDeleteString)(void *)bh_wv2_symbol(L"combase.dll", "WindowsDeleteString");
    g_winrt.create_queue =
        (BhCreateDispatcherQueue)(void *)bh_wv2_symbol(L"CoreMessaging.dll", "CreateDispatcherQueueController");
    return g_winrt.initialize != NULL && g_winrt.uninitialize != NULL && g_winrt.activate != NULL &&
           g_winrt.create_string != NULL && g_winrt.delete_string != NULL && g_winrt.create_queue != NULL;
}

static bool bh_wv2_adopt_module(HMODULE module) {
    if (module == NULL) {
        return false;
    }
    g_wv2_loader = (BhCreateWithOptions)(void *)GetProcAddress(module, "CreateCoreWebView2EnvironmentWithOptions");
    g_wv2_client = (BhCreateInternal)(void *)GetProcAddress(module, "CreateWebViewEnvironmentWithOptionsInternal");
    if (g_wv2_loader == NULL && g_wv2_client == NULL) {
        FreeLibrary(module);
        return false;
    }
    g_wv2_module = module;
    return true;
}

static void bh_wv2_drop_module(void) {
    bh_wv2_reap_closed();
    if (g_wv2_module == NULL || !bh_wv2_await_workers(BH_WV2_CLOSE_TIMEOUT_MS) ||
        atomic_load_explicit(&g_wv2_live_views, memory_order_acquire) != 0) {
        return;
    }
    FreeLibrary(g_wv2_module);
    g_wv2_module = NULL;
    g_wv2_loader = NULL;
    g_wv2_client = NULL;
}

static bool bh_wv2_installed_client(HKEY root, const wchar_t *branch) {
    wchar_t key[BH_WEB_PATH_CAP];
    swprintf(key, BH_WEB_PATH_CAP, L"%ls%ls", branch, BH_WV2_CLIENT_KEY);
    wchar_t version[64];
    wchar_t location[BH_WEB_PATH_CAP];
    DWORD version_size = sizeof(version);
    DWORD location_size = sizeof(location);
    if (RegGetValueW(root, key, L"pv", RRF_RT_REG_SZ, NULL, version, &version_size) != ERROR_SUCCESS ||
        RegGetValueW(root, key, L"location", RRF_RT_REG_SZ, NULL, location, &location_size) != ERROR_SUCCESS) {
        return false;
    }
    wchar_t path[BH_WEB_PATH_CAP];
    if (swprintf(path, BH_WEB_PATH_CAP, L"%ls\\%ls\\EBWebView\\x64\\EmbeddedBrowserWebView.dll", location, version) < 0) {
        return false;
    }
    return bh_wv2_adopt_module(LoadLibraryExW(path, NULL, LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_DEFAULT_DIRS));
}

static bool bh_wv2_resolve_runtime(const uint8_t *path, size_t len) {
    if (g_wv2_module != NULL) {
        return true;
    }
    if (len > 0u) {
        return bh_wv2_adopt_module(bh_web_load_library(path, len, L"WebView2Loader.dll"));
    }
    return bh_wv2_adopt_module(bh_web_load_library(NULL, 0u, L"WebView2Loader.dll")) ||
           bh_wv2_installed_client(HKEY_LOCAL_MACHINE, L"SOFTWARE\\WOW6432Node\\") ||
           bh_wv2_installed_client(HKEY_CURRENT_USER, L"Software\\");
}

static uint32_t bh_web_load_chrome(const uint8_t *path, size_t len) {
    if (!bh_wv2_resolve_runtime(path, len)) {
        return bh_win_refuse("WebView2 runtime is not installed");
    }
    if (!bh_wv2_load_winrt()) {
        bh_wv2_drop_module();
        return bh_win_refuse("Windows composition and capture APIs are not available");
    }
    BhWebEngine engine = {0};
    engine.abi = BH_ABI_VERSION;
    engine.engine = BH_ENGINE_CHROME;
    engine.open = bh_webview2_open;
    engine.command = bh_webview2_command;
    engine.input = bh_webview2_input;
    engine.tick = bh_webview2_tick;
    engine.close = bh_webview2_close;
    engine.shutdown = bh_webview2_shutdown;
    bh_web_install_engine(&engine);
    return 1u;
}

uint32_t bh_web_engine_load(uint32_t engine, const uint8_t *library_path, size_t len) {
    if (engine != BH_ENGINE_SERVO && engine != BH_ENGINE_CHROME) {
        return bh_win_refuse("web engine is not available on windows");
    }
    bh_win_prepare();
    AcquireSRWLockExclusive(&g_open_lock);
    uint32_t loaded = 1u;
    if (bh_web_engine(engine).open == NULL) {
        loaded = engine == BH_ENGINE_SERVO ? bh_web_load_servo(library_path, len) : bh_web_load_chrome(library_path, len);
    }
    ReleaseSRWLockExclusive(&g_open_lock);
    return loaded;
}

uint64_t bh_web_engines_mask(void) {
    uint64_t mask = 0u;
    if (bh_web_engine(BH_ENGINE_SERVO).open != NULL) {
        mask |= 1ull << BH_ENGINE_SERVO;
    }
    if (bh_web_engine(BH_ENGINE_CHROME).open != NULL) {
        mask |= 1ull << BH_ENGINE_CHROME;
    }
    return mask;
}

static void bh_web_view_dispose(BhWebView *view) {
    void (*close_view)(uint64_t) = bh_web_engine(view->engine).close;
    if (view->view != 0u && close_view != NULL) {
        close_view(view->view);
    }
    bh_audio_close(view->audio_port);
    for (uint32_t i = 0; i < BH_WEB_VIEW_SURFACES; ++i) {
        bh_gfx_forget_shared(view->surfaces[i]);
    }
    free(view);
}

void bh_web_view_close(void *opaque) {
    BhWebView *view = (BhWebView *)opaque;
    bh_web_lock();
    view->closing = true;
    for (uint32_t i = 0; i < BH_MAX_SOURCES; ++i) {
        if (g_views[i] == view) {
            g_views[i] = NULL;
        }
    }
    bool opening = view->opening;
    uint64_t bound_view = view->view;
    void (*cancel_open)(uint64_t) = g_engines[view->engine].close;
    bh_web_unlock();
    if (!opening) {
        bh_web_view_dispose(view);
    } else if (bound_view != 0u && cancel_open != NULL) {
        cancel_open(bound_view);
    }
}

static uint64_t bh_web_reserve(BhWebView *view) {
    bh_web_lock();
    for (uint32_t i = 0; i < BH_MAX_SOURCES; ++i) {
        if (g_views[i] == NULL) {
            view->source = bh_source_add_web(view, &view->slot);
            if (view->source != 0u) {
                g_views[i] = view;
            }
            break;
        }
    }
    uint64_t source = view->source;
    bh_web_unlock();
    return source;
}

uint64_t bh_web_open(const BhWebDesc *desc, const uint8_t *url, size_t url_len) {
    if (desc == NULL || desc->w == 0u || desc->h == 0u) {
        bh_common_set_error("web source needs a size");
        return 0u;
    }
    uint32_t engine = desc->engine;
    if (engine >= BH_WEB_ENGINE_SLOTS) {
        bh_common_set_error("web engine is not loaded");
        return 0u;
    }
    BhWebView *view = (BhWebView *)calloc(1, sizeof(BhWebView));
    if (view == NULL) {
        return 0u;
    }
    view->engine = engine;
    view->opening_thread = GetCurrentThreadId();
    view->opening = true;
    AcquireSRWLockExclusive(&g_open_lock);
    uint64_t (*open_view)(const BhWebDesc *, const uint8_t *, size_t) = bh_web_engine(engine).open;
    if (open_view == NULL) {
        bh_common_set_error("web engine is not loaded");
    }
    uint64_t source = open_view != NULL ? bh_web_reserve(view) : 0u;
    if (source == 0u) {
        ReleaseSRWLockExclusive(&g_open_lock);
        free(view);
        return 0u;
    }
    uint64_t opened = open_view(desc, url, url_len);
    bh_web_lock();
    view->view = opened;
    view->opening = false;
    bool closed_early = view->closing;
    bh_web_unlock();
    if (closed_early) {
        bh_web_view_dispose(view);
        bh_common_set_error("web source was closed while it was opening");
        source = 0u;
    } else if (opened == 0u) {
        bh_source_close(source);
        source = 0u;
    }
    ReleaseSRWLockExclusive(&g_open_lock);
    return source;
}

uint32_t bh_web_command(uint64_t source, uint32_t op, const uint8_t *arg, size_t len) {
    uint32_t (*command)(uint64_t, uint32_t, const uint8_t *, size_t) = NULL;
    uint64_t view_id = 0u;
    bh_web_lock();
    BhWebView *view = bh_web_find_source_locked(source);
    if (view != NULL) {
        command = g_engines[view->engine].command;
        view_id = view->view;
    }
    bh_web_unlock();
    return command != NULL ? command(view_id, op, arg, len) : 0u;
}

uint32_t bh_web_input(uint64_t source, const BhInput *event) {
    uint32_t (*input)(uint64_t, const BhInput *) = NULL;
    uint64_t view_id = 0u;
    bh_web_lock();
    BhWebView *view = bh_web_find_source_locked(source);
    if (view != NULL && event != NULL) {
        input = g_engines[view->engine].input;
        view_id = view->view;
    }
    bh_web_unlock();
    return input != NULL ? input(view_id, event) : 0u;
}

void bh_web_tick_all(uint64_t target_ns) {
    uint32_t engines[BH_MAX_SOURCES];
    uint64_t views[BH_MAX_SOURCES];
    uint32_t count = 0u;
    bh_web_lock();
    for (uint32_t i = 0; i < BH_MAX_SOURCES; ++i) {
        if (g_views[i] != NULL && g_views[i]->view != 0u) {
            engines[count] = g_views[i]->engine;
            views[count] = g_views[i]->view;
            count += 1u;
        }
    }
    bh_web_unlock();
    for (uint32_t i = 0; i < count; ++i) {
        uint32_t (*tick)(uint64_t, uint64_t) = bh_web_engine(engines[i]).tick;
        if (tick != NULL) {
            tick(views[i], target_ns);
        }
    }
    bh_wv2_return_copied_frames();
}

void bh_web_shutdown(void) {
    AcquireSRWLockExclusive(&g_open_lock);
    for (uint32_t i = 0; i < BH_WEB_ENGINE_SLOTS; ++i) {
        bh_web_lock();
        void (*shutdown)(void) = g_engines[i].shutdown;
        memset(&g_engines[i], 0, sizeof(g_engines[i]));
        bh_web_unlock();
        if (shutdown != NULL) {
            shutdown();
        }
    }
    ReleaseSRWLockExclusive(&g_open_lock);
}
