#include <process.h>
#include <string.h>
#include "win_internal.h"

#define BH_HOTKEY_SLOTS 128u
#define BH_HOTKEY_CLASS L"BloodyObsHotkeys"
#define BH_HOTKEY_REGISTER (WM_APP + 1u)
#define BH_HOTKEY_UNREGISTER (WM_APP + 2u)
#define BH_HOTKEY_CLOSE (WM_APP + 3u)
#define BH_HOTKEY_RELEASE_POLL_MS 10u
#define BH_HOTKEY_MODIFIERS ((uint32_t)(MOD_ALT | MOD_CONTROL | MOD_SHIFT | MOD_WIN))
#define BH_HOTKEY_MAX_KEY 0xfeu

typedef struct BhHotkey {
    uint64_t handle;
    uint32_t keycode;
    uint32_t mods;
    bool held;
} BhHotkey;

typedef struct BhHotkeyRequest {
    uint32_t keycode;
    uint32_t mods;
    uint64_t handle;
    bool duplicate;
} BhHotkeyRequest;

typedef struct BhHotkeyStart {
    HANDLE ready;
    HWND window;
} BhHotkeyStart;

static BhHotkey g_hotkeys[BH_HOTKEY_SLOTS];
static uint64_t g_hotkey_last_handle;
static SRWLOCK g_hotkey_lock = SRWLOCK_INIT;
static HWND g_hotkey_window;
static HANDLE g_hotkey_thread;

static BhHotkey *bh_hotkey_at(WPARAM identifier) {
    if (identifier == 0u || identifier > BH_HOTKEY_SLOTS || g_hotkeys[identifier - 1u].handle == 0u) {
        return NULL;
    }
    return &g_hotkeys[identifier - 1u];
}

static void bh_hotkey_emit(const BhHotkey *hotkey, uint32_t pressed) {
    bh_win_event_detail(BH_WIN_EV_HOTKEY, pressed, hotkey->handle, hotkey->keycode, hotkey->mods);
}

static void bh_hotkey_clear(HWND window, uint32_t index) {
    BhHotkey hotkey = g_hotkeys[index];
    KillTimer(window, index + 1u);
    UnregisterHotKey(window, (int)(index + 1u));
    memset(&g_hotkeys[index], 0, sizeof(g_hotkeys[index]));
    if (hotkey.held) {
        bh_hotkey_emit(&hotkey, 0u);
    }
}

static void bh_hotkey_add(HWND window, BhHotkeyRequest *request) {
    uint32_t vacant = BH_HOTKEY_SLOTS;
    for (uint32_t i = 0; i < BH_HOTKEY_SLOTS; ++i) {
        if (g_hotkeys[i].handle == 0u) {
            vacant = vacant == BH_HOTKEY_SLOTS ? i : vacant;
        } else if (g_hotkeys[i].keycode == request->keycode && g_hotkeys[i].mods == request->mods) {
            request->duplicate = true;
            return;
        }
    }
    if (vacant == BH_HOTKEY_SLOTS || !RegisterHotKey(window, (int)(vacant + 1u), request->mods | MOD_NOREPEAT, request->keycode)) {
        return;
    }
    BhHotkey *hotkey = &g_hotkeys[vacant];
    hotkey->handle = ++g_hotkey_last_handle;
    hotkey->keycode = request->keycode;
    hotkey->mods = request->mods;
    hotkey->held = false;
    request->handle = hotkey->handle;
}

static LRESULT bh_hotkey_remove(HWND window, uint64_t handle) {
    for (uint32_t i = 0; i < BH_HOTKEY_SLOTS; ++i) {
        if (g_hotkeys[i].handle == handle && handle != 0u) {
            bh_hotkey_clear(window, i);
            return 1;
        }
    }
    return 0;
}

static LRESULT CALLBACK bh_hotkey_procedure(HWND window, UINT message, WPARAM wide, LPARAM narrow) {
    if (message == WM_HOTKEY) {
        BhHotkey *hotkey = bh_hotkey_at(wide);
        if (hotkey != NULL && HIWORD(narrow) == hotkey->keycode && (LOWORD(narrow) & BH_HOTKEY_MODIFIERS) == hotkey->mods) {
            hotkey->held = true;
            bh_hotkey_emit(hotkey, 1u);
            SetTimer(window, wide, BH_HOTKEY_RELEASE_POLL_MS, NULL);
        }
        return 0;
    }
    if (message == WM_TIMER) {
        BhHotkey *hotkey = bh_hotkey_at(wide);
        if (hotkey != NULL && hotkey->held && (GetAsyncKeyState((int)hotkey->keycode) & 0x8000) == 0) {
            hotkey->held = false;
            KillTimer(window, wide);
            bh_hotkey_emit(hotkey, 0u);
        }
        return 0;
    }
    if (message == BH_HOTKEY_REGISTER) {
        bh_hotkey_add(window, (BhHotkeyRequest *)narrow);
        return 0;
    }
    if (message == BH_HOTKEY_UNREGISTER) {
        return bh_hotkey_remove(window, *(const uint64_t *)narrow);
    }
    if (message == BH_HOTKEY_CLOSE) {
        for (uint32_t i = 0; i < BH_HOTKEY_SLOTS; ++i) {
            if (g_hotkeys[i].handle != 0u) {
                bh_hotkey_clear(window, i);
            }
        }
        DestroyWindow(window);
        PostQuitMessage(0);
        return 0;
    }
    return DefWindowProcW(window, message, wide, narrow);
}

static unsigned __stdcall bh_hotkey_run(void *argument) {
    BhHotkeyStart *start = (BhHotkeyStart *)argument;
    WNDCLASSEXW window_class = {0};
    window_class.cbSize = sizeof(window_class);
    window_class.lpfnWndProc = bh_hotkey_procedure;
    window_class.hInstance = GetModuleHandleW(NULL);
    window_class.lpszClassName = BH_HOTKEY_CLASS;
    RegisterClassExW(&window_class);
    HWND window = CreateWindowExW(0, BH_HOTKEY_CLASS, L"", 0, 0, 0, 0, 0, HWND_MESSAGE, NULL, window_class.hInstance, NULL);
    start->window = window;
    SetEvent(start->ready);
    MSG message;
    while (window != NULL && GetMessageW(&message, NULL, 0u, 0u) > 0) {
        DispatchMessageW(&message);
    }
    return 0u;
}

static bool bh_hotkey_start_locked(void) {
    if (g_hotkey_window != NULL) {
        return true;
    }
    BhHotkeyStart start = {CreateEventW(NULL, TRUE, FALSE, NULL), NULL};
    if (start.ready == NULL) {
        return false;
    }
    HANDLE thread = (HANDLE)_beginthreadex(NULL, 0, bh_hotkey_run, &start, 0, NULL);
    if (thread != NULL) {
        WaitForSingleObject(start.ready, INFINITE);
    }
    CloseHandle(start.ready);
    if (thread != NULL && start.window == NULL) {
        WaitForSingleObject(thread, INFINITE);
        CloseHandle(thread);
        thread = NULL;
    }
    g_hotkey_thread = thread;
    g_hotkey_window = start.window;
    return g_hotkey_window != NULL;
}

uint64_t bh_win_hotkey_register(uint32_t keycode, uint32_t mods) {
    if (keycode == 0u || keycode > BH_HOTKEY_MAX_KEY || (mods & ~BH_HOTKEY_MODIFIERS) != 0u) {
        bh_common_set_error("hotkey needs a virtual key code and MOD_ALT, MOD_CONTROL, MOD_SHIFT or MOD_WIN");
        return 0u;
    }
    bh_win_prepare();
    BhHotkeyRequest request = {keycode, mods, 0u, false};
    bool started = false;
    AcquireSRWLockExclusive(&g_hotkey_lock);
    started = bh_hotkey_start_locked();
    if (started) {
        SendMessageW(g_hotkey_window, BH_HOTKEY_REGISTER, 0, (LPARAM)&request);
    }
    ReleaseSRWLockExclusive(&g_hotkey_lock);
    if (!started) {
        bh_common_set_error("hotkey worker thread or message window could not start");
    } else if (request.handle == 0u) {
        bh_common_set_error(request.duplicate ? "hotkey is already registered"
                                              : "the system refused the hotkey, another registration may own it");
    }
    return request.handle;
}

uint32_t bh_win_hotkey_unregister(uint64_t handle) {
    uint32_t removed = 0u;
    AcquireSRWLockExclusive(&g_hotkey_lock);
    if (g_hotkey_window != NULL) {
        removed = (uint32_t)SendMessageW(g_hotkey_window, BH_HOTKEY_UNREGISTER, 0, (LPARAM)&handle);
    }
    ReleaseSRWLockExclusive(&g_hotkey_lock);
    return removed;
}

void bh_win_hotkey_close_all(void) {
    AcquireSRWLockExclusive(&g_hotkey_lock);
    if (g_hotkey_window != NULL) {
        SendMessageW(g_hotkey_window, BH_HOTKEY_CLOSE, 0, 0);
        WaitForSingleObject(g_hotkey_thread, INFINITE);
        CloseHandle(g_hotkey_thread);
        g_hotkey_thread = NULL;
        g_hotkey_window = NULL;
    }
    ReleaseSRWLockExclusive(&g_hotkey_lock);
}
