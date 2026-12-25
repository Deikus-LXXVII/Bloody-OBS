#include <objbase.h>
#include <stdlib.h>
#include <string.h>
#include "win_internal.h"

#define BH_WEB_PATH_CAP 1024
#define BH_WEB_VIEW_SURFACES 8u
#define BH_WEB_ENGINE_SLOTS 4u

typedef uint32_t (*BhWebEngineEntry)(const BhWebHost *host, BhWebEngine *out);
typedef HRESULT(STDAPICALLTYPE *BhWebViewVersion)(PCWSTR browser_folder, LPWSTR *version);

typedef struct BhWebView {
    uint32_t engine;
    uint64_t view;
    uint64_t source;
    uint32_t slot;
    uint64_t audio_port;
    uint64_t sequence;
    uint64_t surfaces[BH_WEB_VIEW_SURFACES];
    uint32_t next_surface;
} BhWebView;

static BhWebEngine g_engines[BH_WEB_ENGINE_SLOTS];
static BhWebHost g_hosts[BH_WEB_ENGINE_SLOTS];
static BhWebView *g_views[BH_MAX_SOURCES];
static CRITICAL_SECTION g_views_critical;
static INIT_ONCE g_views_once = INIT_ONCE_STATIC_INIT;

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

static BhWebView *bh_web_find_locked(uint32_t engine, uint64_t view) {
    for (uint32_t i = 0; i < BH_MAX_SOURCES; ++i) {
        if (g_views[i] != NULL && g_views[i]->engine == engine && g_views[i]->view == view) {
            return g_views[i];
        }
    }
    return NULL;
}

static BhWebView *bh_web_find_source_locked(uint64_t source) {
    for (uint32_t i = 0; i < BH_MAX_SOURCES; ++i) {
        if (g_views[i] != NULL && g_views[i]->source == source) {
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
    if (view != NULL && view->source != 0u) {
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
    if (view != NULL && view->source != 0u) {
        if (view->audio_port == 0u) {
            view->audio_port = bh_audio_open_passive(rate, channels);
            if (view->audio_port != 0u) {
                bh_win_event(BH_EV_WEB_AUDIO_PORT, 0u, view->source, view->audio_port);
            }
        }
        bh_audio_feed_passive(view->audio_port, pcm, frames, pts_ns);
    }
    bh_web_unlock();
}

static void bh_web_on_event(void *context, uint64_t view_id, uint32_t kind, uint32_t code, const uint8_t *text, size_t len) {
    (void)text;
    (void)len;
    bh_web_lock();
    BhWebView *view = bh_web_find_locked((uint32_t)(uintptr_t)context, view_id);
    if (view != NULL) {
        bh_win_event(BH_EV_WEB_STATE, code, view->source, kind);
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

static uint32_t bh_web_load_servo(const uint8_t *path, size_t len) {
    HMODULE module = bh_web_load_library(path, len, L"servo_bridge.dll");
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
    g_engines[BH_ENGINE_SERVO] = engine;
    return 1u;
}

static uint64_t bh_webview2_open(const BhWebDesc *desc, const uint8_t *url, size_t url_len) {
    (void)desc;
    (void)url;
    (void)url_len;
    bh_common_set_error("WebView2 view hosting is not implemented yet");
    return 0u;
}

static void bh_webview2_close(uint64_t view) {
    (void)view;
}

static uint32_t bh_web_load_chrome(const uint8_t *path, size_t len) {
    HMODULE module = bh_web_load_library(path, len, L"WebView2Loader.dll");
    if (module == NULL) {
        return bh_win_fail("WebView2Loader load", HRESULT_FROM_WIN32(GetLastError()));
    }
    BhWebViewVersion query = (BhWebViewVersion)(void *)GetProcAddress(module, "GetAvailableCoreWebView2BrowserVersionString");
    LPWSTR version = NULL;
    bool available = query != NULL && SUCCEEDED(query(NULL, &version)) && version != NULL;
    CoTaskMemFree(version);
    FreeLibrary(module);
    if (!available) {
        return bh_win_refuse("WebView2 runtime is not installed");
    }
    BhWebEngine engine = {0};
    engine.abi = BH_ABI_VERSION;
    engine.engine = BH_ENGINE_CHROME;
    engine.open = bh_webview2_open;
    engine.close = bh_webview2_close;
    g_engines[BH_ENGINE_CHROME] = engine;
    return 1u;
}

uint32_t bh_web_engine_load(uint32_t engine, const uint8_t *library_path, size_t len) {
    if (engine != BH_ENGINE_SERVO && engine != BH_ENGINE_CHROME) {
        return bh_win_refuse("web engine is not available on windows");
    }
    bh_win_prepare();
    if (g_engines[engine].open != NULL) {
        return 1u;
    }
    return engine == BH_ENGINE_SERVO ? bh_web_load_servo(library_path, len) : bh_web_load_chrome(library_path, len);
}

uint64_t bh_web_engines_mask(void) {
    uint64_t mask = 0u;
    if (g_engines[BH_ENGINE_SERVO].open != NULL) {
        mask |= 1ull << BH_ENGINE_SERVO;
    }
    if (g_engines[BH_ENGINE_CHROME].open != NULL) {
        mask |= 1ull << BH_ENGINE_CHROME;
    }
    return mask;
}

void bh_web_view_close(void *opaque) {
    BhWebView *view = (BhWebView *)opaque;
    bh_web_lock();
    for (uint32_t i = 0; i < BH_MAX_SOURCES; ++i) {
        if (g_views[i] == view) {
            g_views[i] = NULL;
        }
    }
    bh_web_unlock();
    if (g_engines[view->engine].close != NULL) {
        g_engines[view->engine].close(view->view);
    }
    if (view->audio_port != 0u) {
        bh_audio_close(view->audio_port);
    }
    for (uint32_t i = 0; i < BH_WEB_VIEW_SURFACES; ++i) {
        bh_gfx_forget_shared(view->surfaces[i]);
    }
    free(view);
}

uint64_t bh_web_open(const BhWebDesc *desc, const uint8_t *url, size_t url_len) {
    if (desc == NULL || desc->w == 0u || desc->h == 0u) {
        bh_common_set_error("web source needs a size");
        return 0u;
    }
    uint32_t engine = desc->engine;
    if (engine >= BH_WEB_ENGINE_SLOTS || g_engines[engine].open == NULL) {
        bh_common_set_error("web engine is not loaded");
        return 0u;
    }
    BhWebView *view = (BhWebView *)calloc(1, sizeof(BhWebView));
    if (view == NULL) {
        return 0u;
    }
    view->engine = engine;
    view->view = g_engines[engine].open(desc, url, url_len);
    if (view->view == 0u) {
        free(view);
        return 0u;
    }
    bool registered = false;
    bh_web_lock();
    for (uint32_t i = 0; i < BH_MAX_SOURCES && !registered; ++i) {
        if (g_views[i] == NULL) {
            g_views[i] = view;
            registered = true;
        }
    }
    uint32_t slot = 0u;
    uint64_t source = registered ? bh_source_add_web(view, &slot) : 0u;
    view->slot = slot;
    view->source = source;
    bh_web_unlock();
    if (source == 0u) {
        bh_web_view_close(view);
    }
    return source;
}

uint32_t bh_web_command(uint64_t source, uint32_t op, const uint8_t *arg, size_t len) {
    bh_web_lock();
    BhWebView *view = bh_web_find_source_locked(source);
    uint32_t done = view != NULL && g_engines[view->engine].command != NULL
                        ? g_engines[view->engine].command(view->view, op, arg, len)
                        : 0u;
    bh_web_unlock();
    return done;
}

uint32_t bh_web_input(uint64_t source, const BhInput *event) {
    bh_web_lock();
    BhWebView *view = bh_web_find_source_locked(source);
    uint32_t done = view != NULL && event != NULL && g_engines[view->engine].input != NULL
                        ? g_engines[view->engine].input(view->view, event)
                        : 0u;
    bh_web_unlock();
    return done;
}

void bh_web_tick_all(uint64_t target_ns) {
    uint32_t engines[BH_MAX_SOURCES];
    uint64_t views[BH_MAX_SOURCES];
    uint32_t count = 0u;
    bh_web_lock();
    for (uint32_t i = 0; i < BH_MAX_SOURCES; ++i) {
        if (g_views[i] != NULL) {
            engines[count] = g_views[i]->engine;
            views[count] = g_views[i]->view;
            count += 1u;
        }
    }
    bh_web_unlock();
    for (uint32_t i = 0; i < count; ++i) {
        if (g_engines[engines[i]].tick != NULL) {
            g_engines[engines[i]].tick(views[i], target_ns);
        }
    }
}

void bh_web_shutdown(void) {
    for (uint32_t i = 0; i < BH_WEB_ENGINE_SLOTS; ++i) {
        if (g_engines[i].shutdown != NULL) {
            g_engines[i].shutdown();
        }
        memset(&g_engines[i], 0, sizeof(g_engines[i]));
    }
}
