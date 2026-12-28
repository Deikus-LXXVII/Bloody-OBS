#include "win_internal.h"
#include <commctrl.h>
#include <dwmapi.h>
#include <math.h>
#include <string.h>
#include <windowsx.h>

#define BH_ADOPTED_WINDOWS 32u
#define BH_CHROME_SUBCLASS 1u
#define BH_CHROME_PATH_CAP 1024u
#define BH_CHROME_MIN_SCALE 0.5f
#define BH_ICON_GROUP_RESOURCE 14

#define BH_DWM_DARK_MODE 20u
#define BH_DWM_BORDER_COLOR 34u
#define BH_DWM_CAPTION_COLOR 35u
#define BH_DWM_TEXT_COLOR 36u
#define BH_DWM_BACKDROP_TYPE 38u
#define BH_DWM_BACKDROP_NONE 1

#define BH_UI_EVENT_DOWN 4u
#define BH_UI_EVENT_UP 5u
#define BH_UI_MOD_CMD 1u
#define BH_UI_MOD_SHIFT 2u
#define BH_UI_MOD_OPT 4u
#define BH_UI_MOD_CTRL 8u
#define BH_UI_BUTTON_SHIFT 16u
#define BH_UI_BUTTON_RIGHT 1u
#define BH_UI_BUTTON_MIDDLE 2u

extern void *ui_win_hwnd_for_host(uint64_t host);
extern uint64_t ui_win_post_wake(uint64_t host);
extern uint64_t blood_ui_post_event(uint64_t host, uint64_t kind, uint64_t mods, int64_t a, int64_t b);
extern float blood_ui_ui_scale(uint64_t host);

uint64_t bh_win_post_wake_stub(uint64_t host) {
    (void)host;
    return 0u;
}

uint64_t bh_win_post_event_stub(uint64_t host, uint64_t kind, uint64_t mods, int64_t a, int64_t b) {
    (void)host;
    (void)kind;
    (void)mods;
    (void)a;
    (void)b;
    return 0u;
}

float bh_win_ui_scale_stub(uint64_t host) {
    (void)host;
    return 1.0f;
}

#if defined(_WIN32)
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wunknown-pragmas"
#pragma comment(linker, "/alternatename:ui_win_hwnd_for_host=bh_win_hwnd_for_host_stub")
#pragma comment(linker, "/alternatename:ui_win_post_wake=bh_win_post_wake_stub")
#pragma comment(linker, "/alternatename:blood_ui_post_event=bh_win_post_event_stub")
#pragma comment(linker, "/alternatename:blood_ui_ui_scale=bh_win_ui_scale_stub")
#pragma clang diagnostic pop
#endif

typedef struct BhAdoptedWindow {
    uint64_t ui_host;
    HWND window;
    uint32_t flags;
    uint32_t held_buttons;
    int32_t last_x;
    int32_t last_y;
    bool left_releasing;
    bool has_chrome;
    BhWindowChrome saved_chrome;
} BhAdoptedWindow;

typedef struct BhIconRequest {
    int width;
    int height;
    HICON icon;
} BhIconRequest;

static BhAdoptedWindow g_adopted[BH_ADOPTED_WINDOWS];
static uint32_t g_adopted_count;
static SRWLOCK g_adopted_lock = SRWLOCK_INIT;
static HICON g_window_icon_small;
static HICON g_window_icon_big;
static SRWLOCK g_window_icon_lock = SRWLOCK_INIT;

static HWND bh_chrome_resolve(uint64_t ui_host) {
    HWND window = ui_host != 0u ? (HWND)ui_win_hwnd_for_host(ui_host) : NULL;
    if (window == NULL || !IsWindow(window)) {
        window = (HWND)(uintptr_t)ui_host;
    }
    if (window == NULL || !IsWindow(window)) {
        bh_common_set_error("window call needs a live UI window");
        return NULL;
    }
    return window;
}

static void bh_adopted_remove_locked(uint32_t index) {
    g_adopted_count -= 1u;
    memmove(&g_adopted[index], &g_adopted[index + 1u], (g_adopted_count - index) * sizeof(g_adopted[0]));
    memset(&g_adopted[g_adopted_count], 0, sizeof(g_adopted[0]));
}

static BhAdoptedWindow *bh_adopted_find_locked(HWND window) {
    for (uint32_t i = 0; i < g_adopted_count; ++i) {
        if (g_adopted[i].window == window) {
            return &g_adopted[i];
        }
    }
    return NULL;
}

static bool bh_adopted_store(uint64_t ui_host, HWND window, uint32_t flags) {
    BhAdoptedWindow adopted = {0};
    adopted.ui_host = ui_host;
    adopted.window = window;
    adopted.flags = flags;
    bool stored = false;
    AcquireSRWLockExclusive(&g_adopted_lock);
    for (uint32_t i = g_adopted_count; i-- > 0u;) {
        if (g_adopted[i].ui_host == ui_host) {
            if (g_adopted[i].window == window) {
                g_adopted[i].flags = flags;
            } else {
                g_adopted[i] = adopted;
            }
            stored = true;
        } else if (g_adopted[i].window == window || !IsWindow(g_adopted[i].window)) {
            bh_adopted_remove_locked(i);
        }
    }
    if (!stored && g_adopted_count < BH_ADOPTED_WINDOWS) {
        g_adopted[g_adopted_count++] = adopted;
        stored = true;
    }
    ReleaseSRWLockExclusive(&g_adopted_lock);
    return stored;
}

static bool bh_adopted_take(uint64_t ui_host, BhAdoptedWindow *adopted_out) {
    bool found = false;
    AcquireSRWLockExclusive(&g_adopted_lock);
    for (uint32_t i = 0; i < g_adopted_count && !found; ++i) {
        if (g_adopted[i].ui_host == ui_host) {
            *adopted_out = g_adopted[i];
            bh_adopted_remove_locked(i);
            found = true;
        }
    }
    ReleaseSRWLockExclusive(&g_adopted_lock);
    return found;
}

static void bh_adopted_forget_window(HWND window) {
    AcquireSRWLockExclusive(&g_adopted_lock);
    for (uint32_t i = g_adopted_count; i-- > 0u;) {
        if (g_adopted[i].window == window) {
            bh_adopted_remove_locked(i);
        }
    }
    ReleaseSRWLockExclusive(&g_adopted_lock);
}

static bool bh_adopted_read(HWND window, BhAdoptedWindow *adopted_out) {
    AcquireSRWLockShared(&g_adopted_lock);
    const BhAdoptedWindow *adopted = bh_adopted_find_locked(window);
    if (adopted != NULL) {
        *adopted_out = *adopted;
    }
    ReleaseSRWLockShared(&g_adopted_lock);
    return adopted != NULL;
}

static uint32_t bh_adopted_track_button(HWND window, uint32_t button, bool pressed, int32_t x, int32_t y) {
    uint32_t held_buttons = 0u;
    AcquireSRWLockExclusive(&g_adopted_lock);
    BhAdoptedWindow *adopted = bh_adopted_find_locked(window);
    if (adopted != NULL) {
        adopted->held_buttons = pressed ? adopted->held_buttons | button : adopted->held_buttons & ~button;
        adopted->last_x = x;
        adopted->last_y = y;
        held_buttons = adopted->held_buttons;
    }
    ReleaseSRWLockExclusive(&g_adopted_lock);
    return held_buttons;
}

static uint32_t bh_adopted_set_left_releasing(HWND window, bool left_releasing) {
    uint32_t held_buttons = 0u;
    AcquireSRWLockExclusive(&g_adopted_lock);
    BhAdoptedWindow *adopted = bh_adopted_find_locked(window);
    if (adopted != NULL) {
        adopted->left_releasing = left_releasing;
        held_buttons = adopted->held_buttons;
    }
    ReleaseSRWLockExclusive(&g_adopted_lock);
    return held_buttons;
}

static bool bh_adopted_lose_capture(HWND window, HWND new_owner, BhAdoptedWindow *lost_out) {
    bool lost = false;
    AcquireSRWLockExclusive(&g_adopted_lock);
    BhAdoptedWindow *adopted = bh_adopted_find_locked(window);
    if (adopted != NULL && adopted->held_buttons != 0u && !(adopted->left_releasing && new_owner == NULL)) {
        *lost_out = *adopted;
        adopted->held_buttons = 0u;
        lost = true;
    }
    ReleaseSRWLockExclusive(&g_adopted_lock);
    return lost;
}

static bool bh_adopted_save_chrome(HWND window, const BhWindowChrome *chrome) {
    AcquireSRWLockExclusive(&g_adopted_lock);
    BhAdoptedWindow *adopted = bh_adopted_find_locked(window);
    if (adopted != NULL) {
        BhWindowChrome *saved = &adopted->saved_chrome;
        if ((chrome->flags & BH_WINDOW_CHROME_CAPTION) != 0u) {
            saved->caption_rgb = chrome->caption_rgb;
            saved->text_rgb = chrome->text_rgb;
        }
        if ((chrome->flags & BH_WINDOW_CHROME_BORDER) != 0u) {
            saved->border_rgb = chrome->border_rgb;
        }
        if ((chrome->flags & BH_WINDOW_CHROME_OWNER) != 0u) {
            saved->owner = chrome->owner;
        }
        saved->flags |= chrome->flags;
        adopted->has_chrome = true;
    }
    ReleaseSRWLockExclusive(&g_adopted_lock);
    return adopted != NULL;
}

void bh_win_chrome_wake_primary(void) {
    uint64_t hosts[BH_ADOPTED_WINDOWS];
    AcquireSRWLockShared(&g_adopted_lock);
    uint32_t count = g_adopted_count;
    for (uint32_t i = 0; i < count; ++i) {
        hosts[i] = g_adopted[i].ui_host;
    }
    ReleaseSRWLockShared(&g_adopted_lock);
    for (uint32_t i = 0; i < count; ++i) {
        if (ui_win_post_wake(hosts[i]) != 0u) {
            return;
        }
    }
}

static uint64_t bh_chrome_current_mods(void) {
    uint64_t mods = 0u;
    if ((GetKeyState(VK_CONTROL) & 0x8000) != 0) {
        mods |= BH_UI_MOD_CMD;
    }
    if ((GetKeyState(VK_SHIFT) & 0x8000) != 0) {
        mods |= BH_UI_MOD_SHIFT;
    }
    if ((GetKeyState(VK_MENU) & 0x8000) != 0) {
        mods |= BH_UI_MOD_OPT;
    }
    if (((GetKeyState(VK_LWIN) | GetKeyState(VK_RWIN)) & 0x8000) != 0) {
        mods |= BH_UI_MOD_CTRL;
    }
    return mods;
}

static float bh_chrome_scale(HWND window, uint64_t ui_host) {
    UINT dpi = GetDpiForWindow(window);
    float ui_scale = blood_ui_ui_scale(ui_host);
    float scale = ((float)(dpi != 0u ? dpi : 96u) / 96.0f) * (ui_scale > 0.0f ? ui_scale : 1.0f);
    return scale >= BH_CHROME_MIN_SCALE ? scale : BH_CHROME_MIN_SCALE;
}

static int64_t bh_chrome_sixteenths(int pixels, float scale) {
    return llround((double)pixels / (double)scale * 16.0);
}

static void bh_chrome_post_click(HWND window, uint64_t ui_host, uint64_t kind, uint64_t button, int32_t x, int32_t y) {
    float scale = bh_chrome_scale(window, ui_host);
    uint64_t mods = bh_chrome_current_mods() | (button << BH_UI_BUTTON_SHIFT);
    blood_ui_post_event(ui_host, kind, mods, bh_chrome_sixteenths(x, scale), bh_chrome_sixteenths(y, scale));
    ui_win_post_wake(ui_host);
}

static bool bh_chrome_menu_is_for_client(HWND window, LPARAM position) {
    if (position == (LPARAM)-1) {
        return true;
    }
    POINT point = {GET_X_LPARAM(position), GET_Y_LPARAM(position)};
    RECT client;
    return ScreenToClient(window, &point) && GetClientRect(window, &client) && PtInRect(&client, point);
}

static void bh_chrome_set_color(HWND window, DWORD attribute, uint32_t rgb) {
    COLORREF color = RGB((rgb >> 16) & 0xffu, (rgb >> 8) & 0xffu, rgb & 0xffu);
    DwmSetWindowAttribute(window, attribute, &color, sizeof(color));
}

static void bh_chrome_apply_attributes(HWND window, const BhWindowChrome *chrome) {
    if ((chrome->flags & BH_WINDOW_CHROME_DARK) != 0u) {
        BOOL dark = TRUE;
        DwmSetWindowAttribute(window, BH_DWM_DARK_MODE, &dark, sizeof(dark));
    }
    if ((chrome->flags & BH_WINDOW_CHROME_CAPTION) != 0u) {
        bh_chrome_set_color(window, BH_DWM_CAPTION_COLOR, chrome->caption_rgb);
        bh_chrome_set_color(window, BH_DWM_TEXT_COLOR, chrome->text_rgb);
    }
    if ((chrome->flags & BH_WINDOW_CHROME_BORDER) != 0u) {
        bh_chrome_set_color(window, BH_DWM_BORDER_COLOR, chrome->border_rgb);
    }
    if ((chrome->flags & BH_WINDOW_CHROME_NO_BACKDROP) != 0u) {
        int backdrop = BH_DWM_BACKDROP_NONE;
        DwmSetWindowAttribute(window, BH_DWM_BACKDROP_TYPE, &backdrop, sizeof(backdrop));
    }
}

static LRESULT bh_chrome_on_left_release(HWND window, WPARAM wide, LPARAM narrow) {
    bh_adopted_set_left_releasing(window, true);
    LRESULT result = DefSubclassProc(window, WM_LBUTTONUP, wide, narrow);
    uint32_t held_buttons = bh_adopted_set_left_releasing(window, false);
    if (held_buttons != 0u && GetCapture() != window) {
        SetCapture(window);
    }
    return result;
}

static LRESULT bh_chrome_on_capture_changed(HWND window, WPARAM wide, LPARAM narrow) {
    BhAdoptedWindow lost;
    if ((HWND)narrow != window && bh_adopted_lose_capture(window, (HWND)narrow, &lost)) {
        for (uint32_t button = BH_UI_BUTTON_RIGHT; button <= BH_UI_BUTTON_MIDDLE; button <<= 1u) {
            if ((lost.held_buttons & button) != 0u) {
                bh_chrome_post_click(window, lost.ui_host, BH_UI_EVENT_UP, button, lost.last_x, lost.last_y);
            }
        }
    }
    return DefSubclassProc(window, WM_CAPTURECHANGED, wide, narrow);
}

static LRESULT bh_chrome_on_setting_change(HWND window, WPARAM wide, LPARAM narrow) {
    LRESULT result = DefSubclassProc(window, WM_SETTINGCHANGE, wide, narrow);
    BhAdoptedWindow adopted;
    if (bh_adopted_read(window, &adopted) && adopted.has_chrome) {
        bh_chrome_apply_attributes(window, &adopted.saved_chrome);
    }
    return result;
}

static LRESULT bh_chrome_on_button(HWND window, UINT message, WPARAM wide, LPARAM narrow, const BhAdoptedWindow *adopted) {
    bool pressed = message == WM_RBUTTONDOWN || message == WM_MBUTTONDOWN;
    uint32_t button = message == WM_RBUTTONDOWN || message == WM_RBUTTONUP ? BH_UI_BUTTON_RIGHT : BH_UI_BUTTON_MIDDLE;
    bool finishes_press = !pressed && (adopted->held_buttons & button) != 0u;
    if ((adopted->flags & BH_WINDOW_CONTEXT_CLICK) == 0u && !finishes_press) {
        return DefSubclassProc(window, message, wide, narrow);
    }
    int32_t x = GET_X_LPARAM(narrow);
    int32_t y = GET_Y_LPARAM(narrow);
    uint32_t held_buttons = bh_adopted_track_button(window, button, pressed, x, y);
    if (pressed) {
        SetCapture(window);
    }
    bh_chrome_post_click(window, adopted->ui_host, pressed ? BH_UI_EVENT_DOWN : BH_UI_EVENT_UP, button, x, y);
    if (!pressed && held_buttons == 0u && (GetKeyState(VK_LBUTTON) & 0x8000) == 0 && GetCapture() == window) {
        ReleaseCapture();
    }
    return 0;
}

static LRESULT CALLBACK bh_chrome_procedure(HWND window, UINT message, WPARAM wide, LPARAM narrow, UINT_PTR identifier,
                                            DWORD_PTR reference) {
    (void)reference;
    BhAdoptedWindow adopted;
    switch (message) {
    case WM_NCDESTROY:
        bh_adopted_forget_window(window);
        RemoveWindowSubclass(window, bh_chrome_procedure, identifier);
        break;
    case WM_LBUTTONUP:
        return bh_chrome_on_left_release(window, wide, narrow);
    case WM_CAPTURECHANGED:
        return bh_chrome_on_capture_changed(window, wide, narrow);
    case WM_SETTINGCHANGE:
        return bh_chrome_on_setting_change(window, wide, narrow);
    case WM_RBUTTONDOWN:
    case WM_RBUTTONUP:
    case WM_MBUTTONDOWN:
    case WM_MBUTTONUP:
    case WM_CONTEXTMENU:
        if (!bh_adopted_read(window, &adopted)) {
            RemoveWindowSubclass(window, bh_chrome_procedure, identifier);
            break;
        }
        if (message != WM_CONTEXTMENU) {
            return bh_chrome_on_button(window, message, wide, narrow, &adopted);
        }
        if ((adopted.flags & BH_WINDOW_CONTEXT_CLICK) != 0u && bh_chrome_menu_is_for_client(window, narrow)) {
            return 0;
        }
        break;
    default:
        break;
    }
    return DefSubclassProc(window, message, wide, narrow);
}

uint32_t bh_window_adopt(uint64_t ui_host, uint32_t flags) {
    HWND window = bh_chrome_resolve(ui_host);
    if (window == NULL) {
        return 0u;
    }
    bool subclassed = SetWindowSubclass(window, bh_chrome_procedure, BH_CHROME_SUBCLASS, 0u);
    if (!subclassed && (flags & BH_WINDOW_CONTEXT_CLICK) != 0u) {
        return bh_win_refuse("context clicks need a window of the calling thread");
    }
    if (!bh_adopted_store(ui_host, window, flags)) {
        RemoveWindowSubclass(window, bh_chrome_procedure, BH_CHROME_SUBCLASS);
        return bh_win_refuse("too many adopted windows");
    }
    return 1u;
}

uint32_t bh_window_release(uint64_t ui_host) {
    BhAdoptedWindow adopted;
    if (!bh_adopted_take(ui_host, &adopted)) {
        return bh_win_refuse("window is not adopted");
    }
    RemoveWindowSubclass(adopted.window, bh_chrome_procedure, BH_CHROME_SUBCLASS);
    return 1u;
}

void bh_win_chrome_close_all(void) {
    BhAdoptedWindow adopted[BH_ADOPTED_WINDOWS];
    AcquireSRWLockExclusive(&g_adopted_lock);
    uint32_t count = g_adopted_count;
    memcpy(adopted, g_adopted, sizeof(adopted));
    memset(g_adopted, 0, sizeof(g_adopted));
    g_adopted_count = 0u;
    ReleaseSRWLockExclusive(&g_adopted_lock);
    for (uint32_t i = 0; i < count; ++i) {
        RemoveWindowSubclass(adopted[i].window, bh_chrome_procedure, BH_CHROME_SUBCLASS);
    }
}

static BOOL CALLBACK bh_icon_from_resource(HMODULE module, LPCWSTR type, LPWSTR name, LONG_PTR argument) {
    (void)type;
    BhIconRequest *request = (BhIconRequest *)argument;
    request->icon = (HICON)LoadImageW(module, name, IMAGE_ICON, request->width, request->height, LR_DEFAULTCOLOR);
    return request->icon == NULL;
}

static HICON bh_icon_beside_program(int width, int height) {
    static const wchar_t icon_name[] = L"bloody-obs.ico";
    wchar_t path[BH_CHROME_PATH_CAP];
    DWORD length = GetModuleFileNameW(NULL, path, BH_CHROME_PATH_CAP);
    wchar_t *separator = length != 0u && length < BH_CHROME_PATH_CAP ? wcsrchr(path, L'\\') : NULL;
    if (separator == NULL || (size_t)(separator + 1 - path) + ARRAYSIZE(icon_name) > BH_CHROME_PATH_CAP) {
        return NULL;
    }
    memcpy(separator + 1, icon_name, sizeof(icon_name));
    return (HICON)LoadImageW(NULL, path, IMAGE_ICON, width, height, LR_LOADFROMFILE);
}

HICON bh_win_load_app_icon(int width, int height) {
    BhIconRequest request = {width, height, NULL};
    EnumResourceNamesW(GetModuleHandleW(NULL), MAKEINTRESOURCEW(BH_ICON_GROUP_RESOURCE), bh_icon_from_resource,
                       (LONG_PTR)&request);
    return request.icon != NULL ? request.icon : bh_icon_beside_program(width, height);
}

static void bh_chrome_set_icon(HWND window) {
    AcquireSRWLockExclusive(&g_window_icon_lock);
    UINT dpi = GetDpiForWindow(window);
    if (g_window_icon_small == NULL) {
        g_window_icon_small = bh_win_load_app_icon(GetSystemMetricsForDpi(SM_CXSMICON, dpi), GetSystemMetricsForDpi(SM_CYSMICON, dpi));
    }
    if (g_window_icon_big == NULL) {
        g_window_icon_big = bh_win_load_app_icon(GetSystemMetricsForDpi(SM_CXICON, dpi), GetSystemMetricsForDpi(SM_CYICON, dpi));
    }
    HICON small_icon = g_window_icon_small;
    HICON big_icon = g_window_icon_big;
    ReleaseSRWLockExclusive(&g_window_icon_lock);
    if (small_icon != NULL) {
        SendMessageW(window, WM_SETICON, ICON_SMALL, (LPARAM)small_icon);
    }
    if (big_icon != NULL) {
        SendMessageW(window, WM_SETICON, ICON_BIG, (LPARAM)big_icon);
    }
}

static bool bh_chrome_set_owner(HWND window, HWND owner) {
    SetLastError(ERROR_SUCCESS);
    if (SetWindowLongPtrW(window, GWLP_HWNDPARENT, (LONG_PTR)owner) == 0 && GetLastError() != ERROR_SUCCESS) {
        bh_win_fail("SetWindowLongPtrW", HRESULT_FROM_WIN32(GetLastError()));
        return false;
    }
    return true;
}

uint32_t bh_window_chrome(uint64_t ui_host, const BhWindowChrome *chrome) {
    if (chrome == NULL) {
        return bh_win_refuse("window chrome is missing");
    }
    HWND window = bh_chrome_resolve(ui_host);
    if (window == NULL) {
        return 0u;
    }
    bh_chrome_apply_attributes(window, chrome);
    if ((chrome->flags & BH_WINDOW_CHROME_ICON) != 0u) {
        bh_chrome_set_icon(window);
    }
    if ((chrome->flags & BH_WINDOW_CHROME_OWNER) != 0u && chrome->owner != 0u) {
        HWND owner = bh_chrome_resolve(chrome->owner);
        if (owner == NULL) {
            return 0u;
        }
        if (owner == window) {
            return bh_win_refuse("a window cannot own itself");
        }
        if (!bh_chrome_set_owner(window, owner)) {
            return 0u;
        }
    }
    if (bh_adopted_save_chrome(window, chrome)) {
        SetWindowSubclass(window, bh_chrome_procedure, BH_CHROME_SUBCLASS, 0u);
    }
    return 1u;
}

uint32_t bh_window_frame(uint64_t ui_host, BhRect *out_screen_rect) {
    if (out_screen_rect == NULL) {
        return bh_win_refuse("window frame needs a rectangle");
    }
    HWND window = bh_chrome_resolve(ui_host);
    RECT frame;
    if (window == NULL || !GetWindowRect(window, &frame)) {
        return 0u;
    }
    out_screen_rect->x = frame.left;
    out_screen_rect->y = frame.top;
    out_screen_rect->w = (uint32_t)(frame.right - frame.left);
    out_screen_rect->h = (uint32_t)(frame.bottom - frame.top);
    return 1u;
}

uint32_t bh_window_raise(uint64_t ui_host) {
    HWND window = bh_chrome_resolve(ui_host);
    if (window == NULL) {
        return 0u;
    }
    if (IsIconic(window)) {
        ShowWindow(window, SW_RESTORE);
    }
    SetForegroundWindow(window);
    BringWindowToTop(window);
    return 1u;
}
