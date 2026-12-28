#include "win_internal.h"
#include <process.h>
#include <shellapi.h>
#include <string.h>

#define BH_TRAY_CLASS L"BloodyObsTray"
#define BH_TRAY_NOTIFY (WM_APP + 1u)
#define BH_TRAY_RENAME (WM_APP + 2u)
#define BH_TRAY_CLOSE (WM_APP + 3u)
#define BH_TRAY_ICON_ID 1u
#define BH_TRAY_ITEMS 128u
#define BH_TRAY_TIP_CAP 128u
#define BH_TRAY_TIP_BYTES (BH_TRAY_TIP_CAP * 3u)
#define BH_TRAY_LABEL_BYTES 96u
#define BH_TRAY_DEFAULT_ICON 32512

typedef struct BhTrayStart {
    HANDLE ready;
    const wchar_t *tooltip;
    HWND window;
} BhTrayStart;

extern HICON bh_win_load_app_icon(int width, int height);
extern void bh_win_chrome_wake_primary(void);

static SRWLOCK g_tray_lock = SRWLOCK_INIT;
static HWND g_tray_window;
static HANDLE g_tray_thread;

static SRWLOCK g_tray_items_lock = SRWLOCK_INIT;
static BhTrayItem g_tray_items[BH_TRAY_ITEMS];
static uint32_t g_tray_item_count;

static _Thread_local NOTIFYICONDATAW t_tray_icon;
static _Thread_local UINT t_tray_taskbar_created;
static _Thread_local bool t_tray_closing;

static void bh_tray_tooltip(const uint8_t *utf8, size_t len, wchar_t out[BH_TRAY_TIP_CAP]) {
    wchar_t wide[BH_TRAY_TIP_BYTES + 1u];
    int length = bh_win_wide(utf8, len < BH_TRAY_TIP_BYTES ? len : BH_TRAY_TIP_BYTES, wide, (int)ARRAYSIZE(wide));
    if (length > (int)BH_TRAY_TIP_CAP - 1) {
        length = (int)BH_TRAY_TIP_CAP - 1;
        length -= IS_HIGH_SURROGATE(wide[length - 1]) ? 1 : 0;
    }
    memcpy(out, wide, (size_t)length * sizeof(wchar_t));
    out[length] = L'\0';
}

static void bh_tray_emit(uint32_t action, uint32_t item_id) {
    bh_win_event(BH_EV_TRAY, action, item_id, 0u);
    bh_win_chrome_wake_primary();
}

static void bh_tray_menu_label(const BhTrayItem *item, wchar_t out[BH_TRAY_LABEL_BYTES * 2u + 1u]) {
    wchar_t wide[BH_TRAY_LABEL_BYTES + 1u];
    const uint8_t *label = (const uint8_t *)item->label;
    int length = bh_win_wide(label, strnlen((const char *)label, BH_TRAY_LABEL_BYTES), wide, (int)ARRAYSIZE(wide));
    uint32_t written = 0u;
    for (int i = 0; i < length; ++i) {
        if (wide[i] == L'&') {
            out[written++] = L'&';
        }
        out[written++] = wide[i];
    }
    out[written] = L'\0';
}

static uint32_t bh_tray_fill_menu(HMENU menu, uint32_t ids_out[BH_TRAY_ITEMS]) {
    wchar_t label[BH_TRAY_LABEL_BYTES * 2u + 1u];
    AcquireSRWLockShared(&g_tray_items_lock);
    uint32_t count = g_tray_item_count;
    for (uint32_t i = 0; i < count; ++i) {
        const BhTrayItem *item = &g_tray_items[i];
        ids_out[i] = item->id;
        if ((item->flags & BH_TRAY_ITEM_SEPARATOR) != 0u) {
            AppendMenuW(menu, MF_SEPARATOR, 0u, NULL);
            continue;
        }
        UINT style = MF_STRING;
        style |= (item->flags & BH_TRAY_ITEM_DISABLED) != 0u ? MF_GRAYED : MF_ENABLED;
        style |= (item->flags & BH_TRAY_ITEM_CHECKED) != 0u ? MF_CHECKED : MF_UNCHECKED;
        bh_tray_menu_label(item, label);
        AppendMenuW(menu, style, i + 1u, label);
    }
    ReleaseSRWLockShared(&g_tray_items_lock);
    return count;
}

static void bh_tray_show_menu(HWND window) {
    HMENU menu = CreatePopupMenu();
    if (menu == NULL) {
        return;
    }
    uint32_t ids[BH_TRAY_ITEMS];
    uint32_t count = bh_tray_fill_menu(menu, ids);
    uint32_t command = 0u;
    if (count != 0u) {
        POINT cursor = {0, 0};
        GetCursorPos(&cursor);
        SetForegroundWindow(window);
        if (!t_tray_closing) {
            command = (uint32_t)TrackPopupMenuEx(menu, TPM_RETURNCMD | TPM_NONOTIFY | TPM_RIGHTBUTTON, cursor.x, cursor.y,
                                                 window, NULL);
        }
        PostMessageW(window, WM_NULL, 0u, 0);
    }
    DestroyMenu(menu);
    if (command != 0u && command <= count && ids[command - 1u] != 0u) {
        bh_tray_emit(BH_TRAY_ACTION_MENU_ITEM, ids[command - 1u]);
    }
}

static LRESULT CALLBACK bh_tray_procedure(HWND window, UINT message, WPARAM wide, LPARAM narrow) {
    if (message == BH_TRAY_NOTIFY) {
        UINT input = LOWORD(narrow);
        if (t_tray_closing) {
            return 0;
        }
        if (input == WM_LBUTTONUP) {
            bh_tray_emit(BH_TRAY_ACTION_CLICK, 0u);
        } else if (input == WM_RBUTTONUP || input == WM_CONTEXTMENU) {
            bh_tray_show_menu(window);
        }
        return 0;
    }
    if (message == BH_TRAY_RENAME) {
        memcpy(t_tray_icon.szTip, (const wchar_t *)narrow, sizeof(t_tray_icon.szTip));
        return Shell_NotifyIconW(NIM_MODIFY, &t_tray_icon) ? 1 : 0;
    }
    if (message == BH_TRAY_CLOSE) {
        t_tray_closing = true;
        EndMenu();
        PostQuitMessage(0);
        return 0;
    }
    if (message == WM_CLOSE) {
        return 0;
    }
    if (message == t_tray_taskbar_created && message != 0u) {
        Shell_NotifyIconW(NIM_ADD, &t_tray_icon);
        return 0;
    }
    return DefWindowProcW(window, message, wide, narrow);
}

static HWND bh_tray_create_window(void) {
    WNDCLASSEXW window_class = {0};
    window_class.cbSize = sizeof(window_class);
    window_class.lpfnWndProc = bh_tray_procedure;
    window_class.hInstance = GetModuleHandleW(NULL);
    window_class.lpszClassName = BH_TRAY_CLASS;
    RegisterClassExW(&window_class);
    HWND window = CreateWindowExW(WS_EX_TOOLWINDOW, BH_TRAY_CLASS, L"", WS_POPUP, 0, 0, 0, 0, NULL, NULL,
                                  window_class.hInstance, NULL);
    if (window != NULL) {
        t_tray_taskbar_created = RegisterWindowMessageW(L"TaskbarCreated");
        ChangeWindowMessageFilterEx(window, t_tray_taskbar_created, MSGFLT_ALLOW, NULL);
    }
    return window;
}

static unsigned __stdcall bh_tray_run(void *argument) {
    BhTrayStart *start = (BhTrayStart *)argument;
    HWND window = bh_tray_create_window();
    HICON owned_icon = bh_win_load_app_icon(GetSystemMetrics(SM_CXSMICON), GetSystemMetrics(SM_CYSMICON));
    t_tray_icon.cbSize = sizeof(t_tray_icon);
    t_tray_icon.hWnd = window;
    t_tray_icon.uID = BH_TRAY_ICON_ID;
    t_tray_icon.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
    t_tray_icon.uCallbackMessage = BH_TRAY_NOTIFY;
    t_tray_icon.hIcon = owned_icon != NULL ? owned_icon : LoadIconW(NULL, MAKEINTRESOURCEW(BH_TRAY_DEFAULT_ICON));
    memcpy(t_tray_icon.szTip, start->tooltip, sizeof(t_tray_icon.szTip));
    bool shown = window != NULL && Shell_NotifyIconW(NIM_ADD, &t_tray_icon);
    start->window = shown ? window : NULL;
    SetEvent(start->ready);
    MSG message;
    while (shown && GetMessageW(&message, NULL, 0u, 0u) > 0) {
        DispatchMessageW(&message);
    }
    if (shown) {
        Shell_NotifyIconW(NIM_DELETE, &t_tray_icon);
    }
    if (window != NULL) {
        DestroyWindow(window);
    }
    if (owned_icon != NULL) {
        DestroyIcon(owned_icon);
    }
    return 0u;
}

static bool bh_tray_start_locked(const wchar_t *tooltip) {
    BhTrayStart start = {CreateEventW(NULL, TRUE, FALSE, NULL), tooltip, NULL};
    if (start.ready == NULL) {
        return false;
    }
    HANDLE thread = (HANDLE)_beginthreadex(NULL, 0, bh_tray_run, &start, 0, NULL);
    if (thread != NULL) {
        WaitForSingleObject(start.ready, INFINITE);
    }
    CloseHandle(start.ready);
    if (thread != NULL && start.window == NULL) {
        WaitForSingleObject(thread, INFINITE);
        CloseHandle(thread);
        thread = NULL;
    }
    g_tray_thread = thread;
    g_tray_window = start.window;
    return g_tray_window != NULL;
}

uint32_t bh_tray_open(const uint8_t *tooltip_utf8, size_t tooltip_len) {
    if (tooltip_utf8 == NULL || tooltip_len == 0u) {
        return bh_win_refuse("tray icon needs a tooltip");
    }
    bh_win_prepare();
    wchar_t tooltip[BH_TRAY_TIP_CAP] = {0};
    bh_tray_tooltip(tooltip_utf8, tooltip_len, tooltip);
    AcquireSRWLockExclusive(&g_tray_lock);
    bool opened = g_tray_window != NULL ? SendMessageW(g_tray_window, BH_TRAY_RENAME, 0u, (LPARAM)tooltip) != 0
                                        : bh_tray_start_locked(tooltip);
    ReleaseSRWLockExclusive(&g_tray_lock);
    return opened ? 1u : bh_win_refuse("the taskbar refused the tray icon");
}

uint32_t bh_tray_update(const BhTrayItem *items, size_t count) {
    if (count > BH_TRAY_ITEMS || (items == NULL && count != 0u)) {
        return bh_win_refuse("tray menu takes at most 128 items");
    }
    AcquireSRWLockShared(&g_tray_lock);
    bool open = g_tray_window != NULL;
    if (open) {
        AcquireSRWLockExclusive(&g_tray_items_lock);
        if (count != 0u) {
            memcpy(g_tray_items, items, count * sizeof(items[0]));
        }
        g_tray_item_count = (uint32_t)count;
        ReleaseSRWLockExclusive(&g_tray_items_lock);
    }
    ReleaseSRWLockShared(&g_tray_lock);
    return open ? 1u : bh_win_refuse("tray icon is not open");
}

void bh_tray_close(void) {
    AcquireSRWLockExclusive(&g_tray_lock);
    if (g_tray_window != NULL) {
        SendMessageW(g_tray_window, BH_TRAY_CLOSE, 0u, 0);
        WaitForSingleObject(g_tray_thread, INFINITE);
        CloseHandle(g_tray_thread);
        g_tray_thread = NULL;
        g_tray_window = NULL;
        g_tray_item_count = 0u;
    }
    ReleaseSRWLockExclusive(&g_tray_lock);
}
