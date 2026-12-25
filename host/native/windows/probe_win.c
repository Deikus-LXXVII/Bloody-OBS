#include <process.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>
#include "win_internal.h"

#define BH_PROBE_RACE_CLOCK 1u
#define BH_PROBE_RACE_SOURCE 2u
#define BH_PROBE_RACE_CLOSE_SOURCES 3u
#define BH_PROBE_RACE_EFFECT 4u
#define BH_PROBE_RACE_CLOCK_WAIT 5u
#define BH_PROBE_EFFECT_FRAMES 256u
#define BH_PROBE_PATH_CAP 1024
#define BH_PROBE_CLASS L"BloodyObsProbe"

typedef struct BhProbeRace {
    uint32_t action;
    uint64_t object;
    uint32_t rounds;
} BhProbeRace;

static HANDLE g_probe_thread;
static HANDLE g_probe_started;
static BhProbeRace g_probe_race;
static _Atomic uint64_t g_probe_accepted;
static HANDLE g_probe_locked = INVALID_HANDLE_VALUE;
static HANDLE g_probe_ring_mapping;
static _Atomic uint32_t *g_probe_ring_magic;

static bool bh_probe_race_step(const BhProbeRace *race, uint32_t round) {
    static const uint8_t recolor[] = "color=#00FF00";
    float pcm[BH_PROBE_EFFECT_FRAMES * 2u] = {0};
    switch (race->action) {
        case BH_PROBE_RACE_CLOCK:
            return bh_clock_demand(race->object, round & 1u) != 0u;
        case BH_PROBE_RACE_SOURCE:
            bh_source_active(race->object, round & 1u);
            return bh_source_update(race->object, recolor, sizeof(recolor) - 1u) != 0u;
        case BH_PROBE_RACE_CLOSE_SOURCES:
            bh_sources_close_all();
            Sleep(1u);
            return true;
        case BH_PROBE_RACE_EFFECT:
            return bh_win_fx_process(race->object, pcm, BH_PROBE_EFFECT_FRAMES) != 0u;
        case BH_PROBE_RACE_CLOCK_WAIT: {
            BhTick tick = {0};
            bh_clock_demand(race->object, 0u);
            bh_clock_wait(race->object, &tick);
            return tick.woke_ns != 0u;
        }
        default:
            return false;
    }
}

static unsigned __stdcall bh_probe_race_run(void *argument) {
    const BhProbeRace *race = (const BhProbeRace *)argument;
    for (uint32_t round = 0u; round < race->rounds; ++round) {
        if (bh_probe_race_step(race, round)) {
            atomic_fetch_add_explicit(&g_probe_accepted, 1u, memory_order_relaxed);
        }
        if (round == 0u) {
            SetEvent(g_probe_started);
        }
    }
    SetEvent(g_probe_started);
    return 0u;
}

uint32_t bh_win_probe_race(uint32_t action, uint64_t object, uint32_t rounds) {
    if (g_probe_thread != NULL) {
        return 0u;
    }
    g_probe_race = (BhProbeRace){action, object, rounds};
    atomic_store_explicit(&g_probe_accepted, 0u, memory_order_relaxed);
    g_probe_started = CreateEventW(NULL, TRUE, FALSE, NULL);
    if (g_probe_started == NULL) {
        return 0u;
    }
    g_probe_thread = (HANDLE)_beginthreadex(NULL, 0, bh_probe_race_run, &g_probe_race, 0, NULL);
    if (g_probe_thread != NULL) {
        WaitForSingleObject(g_probe_started, INFINITE);
    } else {
        CloseHandle(g_probe_started);
        g_probe_started = NULL;
    }
    return g_probe_thread != NULL ? 1u : 0u;
}

uint64_t bh_win_probe_race_accepted(void) {
    return atomic_load_explicit(&g_probe_accepted, memory_order_relaxed);
}

uint32_t bh_win_probe_race_pending(void) {
    return g_probe_thread != NULL && WaitForSingleObject(g_probe_thread, 0u) == WAIT_TIMEOUT ? 1u : 0u;
}

uint32_t bh_win_probe_race_join(uint32_t timeout_ms) {
    if (g_probe_thread == NULL || WaitForSingleObject(g_probe_thread, timeout_ms) != WAIT_OBJECT_0) {
        return 0u;
    }
    CloseHandle(g_probe_thread);
    CloseHandle(g_probe_started);
    g_probe_thread = NULL;
    g_probe_started = NULL;
    return 1u;
}

uint32_t bh_win_probe_key(uint32_t keycode, uint32_t mods, uint32_t pressed) {
    WORD keys[5];
    uint32_t count = 0u;
    if ((mods & MOD_CONTROL) != 0u) {
        keys[count++] = VK_CONTROL;
    }
    if ((mods & MOD_ALT) != 0u) {
        keys[count++] = VK_MENU;
    }
    if ((mods & MOD_SHIFT) != 0u) {
        keys[count++] = VK_SHIFT;
    }
    if ((mods & MOD_WIN) != 0u) {
        keys[count++] = VK_LWIN;
    }
    keys[count++] = (WORD)keycode;
    INPUT inputs[5];
    memset(inputs, 0, sizeof(inputs));
    for (uint32_t i = 0; i < count; ++i) {
        inputs[i].type = INPUT_KEYBOARD;
        inputs[i].ki.wVk = pressed != 0u ? keys[i] : keys[count - 1u - i];
        inputs[i].ki.dwFlags = pressed != 0u ? 0u : KEYEVENTF_KEYUP;
    }
    return SendInput(count, inputs, sizeof(INPUT)) == count ? 1u : 0u;
}

static bool bh_probe_path(const uint8_t *path, size_t len, wchar_t *out) {
    return bh_win_wide(path, len, out, BH_PROBE_PATH_CAP) > 0;
}

uint32_t bh_win_probe_module_loaded(const uint8_t *path, size_t len) {
    wchar_t wide[BH_PROBE_PATH_CAP];
    return bh_probe_path(path, len, wide) && GetModuleHandleW(wide) != NULL ? 1u : 0u;
}

uint32_t bh_win_probe_lock_file(const uint8_t *path, size_t len, const uint8_t *bytes, size_t count) {
    wchar_t wide[BH_PROBE_PATH_CAP];
    if (g_probe_locked != INVALID_HANDLE_VALUE || !bh_probe_path(path, len, wide) || count > MAXDWORD) {
        return 0u;
    }
    g_probe_locked = CreateFileW(wide, GENERIC_WRITE, 0u, NULL, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    if (g_probe_locked == INVALID_HANDLE_VALUE) {
        return 0u;
    }
    DWORD written = 0u;
    return WriteFile(g_probe_locked, bytes, (DWORD)count, &written, NULL) && written == (DWORD)count ? 1u : 0u;
}

void bh_win_probe_unlock_file(void) {
    if (g_probe_locked != INVALID_HANDLE_VALUE) {
        CloseHandle(g_probe_locked);
        g_probe_locked = INVALID_HANDLE_VALUE;
    }
}

uint32_t bh_win_probe_ring_magic(void) {
    if (g_probe_ring_magic == NULL) {
        wchar_t name[64];
        swprintf(name, 64, L"Local\\BloodyOBS_VCam_%lu", (unsigned long)GetCurrentProcessId());
        g_probe_ring_mapping = OpenFileMappingW(FILE_MAP_READ, FALSE, name);
        g_probe_ring_magic =
            g_probe_ring_mapping != NULL ? (_Atomic uint32_t *)MapViewOfFile(g_probe_ring_mapping, FILE_MAP_READ, 0, 0, 0) : NULL;
    }
    return g_probe_ring_magic != NULL ? atomic_load_explicit(g_probe_ring_magic, memory_order_acquire) : UINT32_MAX;
}

void bh_win_probe_ring_release(void) {
    if (g_probe_ring_magic != NULL) {
        UnmapViewOfFile((const void *)g_probe_ring_magic);
        g_probe_ring_magic = NULL;
    }
    if (g_probe_ring_mapping != NULL) {
        CloseHandle(g_probe_ring_mapping);
        g_probe_ring_mapping = NULL;
    }
}

uint64_t bh_win_probe_window_open(void) {
    WNDCLASSEXW window_class = {0};
    window_class.cbSize = sizeof(window_class);
    window_class.lpfnWndProc = DefWindowProcW;
    window_class.hInstance = GetModuleHandleW(NULL);
    window_class.hbrBackground = (HBRUSH)GetStockObject(WHITE_BRUSH);
    window_class.lpszClassName = BH_PROBE_CLASS;
    RegisterClassExW(&window_class);
    HWND window = CreateWindowExW(0, BH_PROBE_CLASS, L"bobs-own-window", WS_POPUP | WS_VISIBLE, 60, 60, 200, 120, NULL, NULL,
                                  window_class.hInstance, NULL);
    return (uint64_t)(uintptr_t)window;
}

void bh_win_probe_window_close(uint64_t window) {
    DestroyWindow((HWND)(uintptr_t)window);
}
