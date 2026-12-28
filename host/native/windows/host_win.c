#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "win_internal.h"
#include <combaseapi.h>
#include <psapi.h>

#define BH_CLOCK_IDLE_WAIT_MS 200u
#define BH_FILETIME_TICK_NS 100u
#define BH_DISK_PATH_CAP 4096

typedef struct BhWinClock {
    struct BhWinClock *next;
    uint64_t id;
    uint32_t users;
    bool detached;
    uint32_t num;
    uint32_t den;
    uint64_t index;
    uint64_t start_ns;
    SRWLOCK demand_lock;
    CONDITION_VARIABLE demand_changed;
    uint32_t demand;
} BhWinClock;

typedef struct BhHandleSlot {
    BhHandleKind kind;
    uint32_t generation;
    void *object;
} BhHandleSlot;

static BhHandleSlot g_slots[BH_HANDLE_SLOTS];
static SRWLOCK g_slots_lock = SRWLOCK_INIT;
static SRWLOCK g_media_lock = SRWLOCK_INIT;
static SRWLOCK g_event_lock = SRWLOCK_INIT;
static LARGE_INTEGER g_qpc_freq;
static CO_MTA_USAGE_COOKIE g_mta_cookie;
static _Thread_local HANDLE g_wait_timer;
static BhWinClock *g_clocks;
static SRWLOCK g_clocks_lock = SRWLOCK_INIT;
static uint64_t g_clock_last_id;

static uint64_t bh_handle_encode(uint32_t index, uint32_t generation, BhHandleKind kind) {
    return ((uint64_t)kind << 48) | ((uint64_t)generation << 16) | (uint64_t)(index + 1u);
}

static BhHandleSlot *bh_handle_slot_locked(uint64_t handle, BhHandleKind kind) {
    uint32_t index = (uint32_t)(handle & 0xffffu);
    uint32_t generation = (uint32_t)((handle >> 16) & 0xffffffffu);
    if (index == 0u || index > BH_HANDLE_SLOTS) {
        return NULL;
    }
    BhHandleSlot *slot = &g_slots[index - 1u];
    if (slot->kind != kind || slot->generation != generation || (BhHandleKind)(handle >> 48) != kind) {
        return NULL;
    }
    return slot;
}

uint64_t bh_handle_add(BhHandleKind kind, void *object) {
    uint64_t handle = 0u;
    AcquireSRWLockExclusive(&g_slots_lock);
    for (uint32_t i = 0; i < BH_HANDLE_SLOTS; ++i) {
        if (g_slots[i].kind == BH_HANDLE_FREE) {
            g_slots[i].kind = kind;
            g_slots[i].generation += 1u;
            g_slots[i].object = object;
            handle = bh_handle_encode(i, g_slots[i].generation, kind);
            break;
        }
    }
    ReleaseSRWLockExclusive(&g_slots_lock);
    if (handle == 0u) {
        bh_common_set_error("host handle table is full");
    }
    return handle;
}

void *bh_handle_get(uint64_t handle, BhHandleKind kind) {
    AcquireSRWLockShared(&g_slots_lock);
    BhHandleSlot *slot = bh_handle_slot_locked(handle, kind);
    void *object = slot != NULL ? slot->object : NULL;
    ReleaseSRWLockShared(&g_slots_lock);
    return object;
}

void *bh_handle_acquire(uint64_t handle, BhHandleKind kind, void (*retain)(void *object)) {
    AcquireSRWLockExclusive(&g_slots_lock);
    BhHandleSlot *slot = bh_handle_slot_locked(handle, kind);
    void *object = slot != NULL ? slot->object : NULL;
    if (object != NULL) {
        retain(object);
    }
    ReleaseSRWLockExclusive(&g_slots_lock);
    return object;
}

void *bh_handle_take(uint64_t handle, BhHandleKind kind) {
    void *object = NULL;
    AcquireSRWLockExclusive(&g_slots_lock);
    BhHandleSlot *slot = bh_handle_slot_locked(handle, kind);
    if (slot != NULL) {
        object = slot->object;
        slot->kind = BH_HANDLE_FREE;
        slot->object = NULL;
    }
    ReleaseSRWLockExclusive(&g_slots_lock);
    return object;
}

void *bh_handle_take_any(BhHandleKind kind, uint64_t *handle_out) {
    void *object = NULL;
    AcquireSRWLockExclusive(&g_slots_lock);
    for (uint32_t i = 0; i < BH_HANDLE_SLOTS && object == NULL; ++i) {
        if (g_slots[i].kind == kind) {
            object = g_slots[i].object;
            if (handle_out != NULL) {
                *handle_out = bh_handle_encode(i, g_slots[i].generation, kind);
            }
            g_slots[i].kind = BH_HANDLE_FREE;
            g_slots[i].object = NULL;
        }
    }
    ReleaseSRWLockExclusive(&g_slots_lock);
    return object;
}

void bh_media_lock_shared(void) {
    AcquireSRWLockShared(&g_media_lock);
}

void bh_media_unlock_shared(void) {
    ReleaseSRWLockShared(&g_media_lock);
}

void bh_media_lock_exclusive(void) {
    AcquireSRWLockExclusive(&g_media_lock);
}

void bh_media_unlock_exclusive(void) {
    ReleaseSRWLockExclusive(&g_media_lock);
}

void bh_win_prepare(void) {
    static INIT_ONCE once = INIT_ONCE_STATIC_INIT;
    BOOL pending = FALSE;
    if (InitOnceBeginInitialize(&once, 0, &pending, NULL) && pending) {
        QueryPerformanceFrequency(&g_qpc_freq);
        CoIncrementMTAUsage(&g_mta_cookie);
        InitOnceComplete(&once, 0, NULL);
    }
}

void bh_win_event(uint32_t kind, uint32_t code, uint64_t subject, uint64_t a) {
    bh_win_event_detail(kind, code, subject, a, 0u);
}

void bh_win_event_detail(uint32_t kind, uint32_t code, uint64_t subject, uint64_t a, uint64_t b) {
    BhEvent event = {0};
    event.kind = kind;
    event.code = code;
    event.subject = subject;
    event.a = a;
    event.b = b;
    event.t_ns = bh_now_ns();
    AcquireSRWLockExclusive(&g_event_lock);
    bh_common_event_push(&event);
    ReleaseSRWLockExclusive(&g_event_lock);
}

uint32_t bh_win_fail(const char *context, HRESULT result) {
    char message[BH_ERROR_BUF_CAP];
    snprintf(message, sizeof(message), "%s failed: 0x%08lx", context, (unsigned long)result);
    bh_common_set_error(message);
    return 0u;
}

uint32_t bh_win_refuse(const char *message) {
    bh_common_set_error(message);
    return 0u;
}

uint64_t bh_win_qpc_to_ns(uint64_t counter) {
    bh_win_prepare();
    uint64_t freq = (uint64_t)g_qpc_freq.QuadPart;
    uint64_t seconds = counter / freq;
    uint64_t remainder = counter % freq;
    return seconds * 1000000000ull + (remainder * 1000000000ull) / freq;
}

static bool bh_win_arm_wait_timer(uint64_t remaining_ns) {
    if (g_wait_timer == NULL) {
        g_wait_timer = CreateWaitableTimerExW(NULL, NULL, CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, TIMER_ALL_ACCESS);
    }
    LARGE_INTEGER due;
    due.QuadPart = -(LONGLONG)(remaining_ns / 100ull);
    return g_wait_timer != NULL && due.QuadPart != 0 && SetWaitableTimer(g_wait_timer, &due, 0, NULL, NULL, FALSE);
}

void bh_win_wait_until(uint64_t deadline_ns) {
    uint64_t now = bh_now_ns();
    if (deadline_ns > now && bh_win_arm_wait_timer(deadline_ns - now)) {
        WaitForSingleObject(g_wait_timer, INFINITE);
    }
}

void bh_win_wait_event_until(HANDLE event, uint64_t deadline_ns) {
    uint64_t now = bh_now_ns();
    if (deadline_ns <= now) {
        return;
    }
    if (bh_win_arm_wait_timer(deadline_ns - now)) {
        HANDLE handles[2] = {event, g_wait_timer};
        WaitForMultipleObjects(2u, handles, FALSE, INFINITE);
        return;
    }
    uint64_t milliseconds = (deadline_ns - now + 999999ull) / 1000000ull;
    WaitForSingleObject(event, milliseconds < INFINITE ? (DWORD)milliseconds : INFINITE - 1u);
}

int bh_win_wide(const uint8_t *utf8, size_t len, wchar_t *out, int cap) {
    if (cap <= 0) {
        return 0;
    }
    int written = 0;
    if (utf8 != NULL && len > 0u && len <= INT_MAX) {
        written = MultiByteToWideChar(CP_UTF8, 0, (const char *)utf8, (int)len, out, cap - 1);
    }
    out[written] = L'\0';
    return written;
}

void bh_win_utf8(const wchar_t *wide, uint8_t *out, size_t cap) {
    if (out == NULL || cap == 0u) {
        return;
    }
    memset(out, 0, cap);
    if (wide != NULL) {
        WideCharToMultiByte(CP_UTF8, 0, wide, -1, (char *)out, (int)cap - 1, NULL, NULL);
    }
}

uint32_t bh_abi_version(void) {
    return BH_ABI_VERSION;
}

uint32_t bh_init(const BhInit *init) {
    if (init == NULL || init->abi != BH_ABI_VERSION) {
        return bh_win_refuse("invalid BhInit or ABI mismatch");
    }
    bh_win_prepare();
    bh_common_reset();
    return 1u;
}

void bh_shutdown(void) {
    bh_tray_close();
    bh_win_chrome_close_all();
    bh_win_hotkey_close_all();
    bh_clocks_close_all();
    bh_win_fx_close_all();
    bh_sources_close_all();
    bh_web_shutdown();
    bh_audio_close_all();
    bh_vcam_close_all();
    bh_encoders_close_all();
    bh_gfx_shutdown();
    bh_packets_reset();
    bh_common_reset();
    uint32_t blocked = bh_workers_active();
    if (blocked != 0u) {
        char message[BH_ERROR_BUF_CAP];
        snprintf(message, sizeof(message),
                 blocked == 1u ? "%u worker thread is still blocked by another program"
                               : "%u worker threads are still blocked by another program",
                 blocked);
        bh_common_set_error(message);
    }
}

uint64_t bh_now_ns(void) {
    LARGE_INTEGER counter;
    QueryPerformanceCounter(&counter);
    return bh_win_qpc_to_ns((uint64_t)counter.QuadPart);
}

uint32_t bh_caps(BhCaps *out) {
    if (out == NULL) {
        return 0u;
    }
    bh_win_prepare();
    memset(out, 0, sizeof(*out));
    out->os = 2u;
    out->gfx_api = 2u;
    bh_encoders_caps(&out->encoders, &out->features);
    out->engines = bh_web_engines_mask();
    out->max_texture = D3D11_REQ_TEXTURE2D_U_OR_V_DIMENSION;
    return 1u;
}

uint64_t bh_last_error(uint8_t *msg, size_t cap) {
    return bh_common_get_error(msg, cap);
}

static uint64_t bh_win_filetime_ns(FILETIME time) {
    return (((uint64_t)time.dwHighDateTime << 32) | time.dwLowDateTime) * BH_FILETIME_TICK_NS;
}

static uint64_t bh_win_disk_free(const char *disk_path) {
    wchar_t wide[BH_DISK_PATH_CAP] = L".";
    if (disk_path != NULL && disk_path[0] != '\0'
        && bh_win_wide((const uint8_t *)disk_path, strlen(disk_path), wide, BH_DISK_PATH_CAP) == 0) {
        return 0u;
    }
    ULARGE_INTEGER available;
    return GetDiskFreeSpaceExW(wide, &available, NULL, NULL) ? available.QuadPart : 0u;
}

uint32_t bh_sys_stats(const char *disk_path, BhSysStats *out) {
    if (out == NULL) {
        return 0u;
    }
    memset(out, 0, sizeof(*out));
    FILETIME created;
    FILETIME exited;
    FILETIME kernel;
    FILETIME user;
    PROCESS_MEMORY_COUNTERS memory;
    if (!GetProcessTimes(GetCurrentProcess(), &created, &exited, &kernel, &user)
        || !GetProcessMemoryInfo(GetCurrentProcess(), &memory, sizeof(memory))) {
        return bh_win_fail("process usage query", HRESULT_FROM_WIN32(GetLastError()));
    }
    out->cpu_time_ns = bh_win_filetime_ns(kernel) + bh_win_filetime_ns(user);
    out->wall_time_ns = bh_now_ns();
    out->memory_bytes = memory.WorkingSetSize;
    out->disk_free_bytes = bh_win_disk_free(disk_path);
    return 1u;
}

uint32_t bh_thread_promote(uint32_t role) {
    int priority = role == BH_ROLE_AUDIO ? THREAD_PRIORITY_TIME_CRITICAL : THREAD_PRIORITY_ABOVE_NORMAL;
    return SetThreadPriority(GetCurrentThread(), priority) ? 1u : 0u;
}

uint64_t bh_events_poll(BhEvent *out, size_t cap) {
    return bh_common_event_poll(out, cap);
}

uint64_t bh_enum(uint32_t kind, BhDevice *out, size_t cap) {
    bh_win_prepare();
    uint64_t count = 0u;
    if (kind == BH_SRC_DISPLAY) {
        bh_capture_enum_displays(out, cap, &count);
    } else if (kind == BH_SRC_WINDOW) {
        bh_capture_enum_windows(out, cap, &count);
    } else if (kind == BH_SRC_CAMERA) {
        bh_capture_enum_cameras(out, cap, &count);
    } else if (kind == BH_SRC_APP || kind == BH_ENUM_APP_ALL) {
        bh_capture_enum_apps(out, cap, &count);
    } else if (kind > BH_ENUM_AUDIO_BASE) {
        bh_audio_enum_endpoints(kind - BH_ENUM_AUDIO_BASE, out, cap, &count);
    }
    return count;
}

uint32_t bh_permission(uint32_t kind, uint32_t request) {
    (void)kind;
    (void)request;
    return 1u;
}

uint64_t bh_clock_open(uint32_t num, uint32_t den) {
    if (num == 0u || den == 0u) {
        bh_common_set_error("invalid clock rational");
        return 0u;
    }
    uint64_t step_ns = (uint64_t)den * 1000000000ull / (uint64_t)num;
    if (step_ns == 0u) {
        bh_common_set_error("clock rate is too fast");
        return 0u;
    }
    BhWinClock *clock = (BhWinClock *)calloc(1, sizeof(BhWinClock));
    if (clock == NULL) {
        bh_common_set_error("clock allocation failed");
        return 0u;
    }
    clock->num = num;
    clock->den = den;
    clock->start_ns = bh_now_ns();
    InitializeSRWLock(&clock->demand_lock);
    InitializeConditionVariable(&clock->demand_changed);
    clock->demand = 1u;
    clock->users = 1u;
    AcquireSRWLockExclusive(&g_clocks_lock);
    uint64_t id = ++g_clock_last_id;
    clock->id = id;
    clock->next = g_clocks;
    g_clocks = clock;
    ReleaseSRWLockExclusive(&g_clocks_lock);
    return id;
}

static BhWinClock *bh_clock_acquire(uint64_t id) {
    AcquireSRWLockExclusive(&g_clocks_lock);
    BhWinClock *clock = g_clocks;
    while (clock != NULL && clock->id != id) {
        clock = clock->next;
    }
    if (clock != NULL) {
        clock->users += 1u;
    }
    ReleaseSRWLockExclusive(&g_clocks_lock);
    return clock;
}

static void bh_clock_release(BhWinClock *clock) {
    AcquireSRWLockExclusive(&g_clocks_lock);
    bool last = --clock->users == 0u;
    ReleaseSRWLockExclusive(&g_clocks_lock);
    if (last) {
        free(clock);
    }
}

static BhWinClock *bh_clock_detach(uint64_t id) {
    AcquireSRWLockExclusive(&g_clocks_lock);
    BhWinClock **link = &g_clocks;
    while (*link != NULL && id != 0u && (*link)->id != id) {
        link = &(*link)->next;
    }
    BhWinClock *clock = *link;
    if (clock != NULL) {
        *link = clock->next;
    }
    ReleaseSRWLockExclusive(&g_clocks_lock);
    return clock;
}

static void bh_clock_retire(BhWinClock *clock) {
    AcquireSRWLockExclusive(&clock->demand_lock);
    clock->detached = true;
    WakeAllConditionVariable(&clock->demand_changed);
    ReleaseSRWLockExclusive(&clock->demand_lock);
    bh_clock_release(clock);
}

static bool bh_clock_park(BhWinClock *clock, bool *detached_out) {
    AcquireSRWLockExclusive(&clock->demand_lock);
    bool parked = clock->demand == 0u && !clock->detached;
    ULONGLONG deadline = GetTickCount64() + BH_CLOCK_IDLE_WAIT_MS;
    while (clock->demand == 0u && !clock->detached) {
        ULONGLONG now = GetTickCount64();
        if (now >= deadline ||
            !SleepConditionVariableSRW(&clock->demand_changed, &clock->demand_lock, (DWORD)(deadline - now), 0u)) {
            break;
        }
    }
    *detached_out = clock->detached;
    ReleaseSRWLockExclusive(&clock->demand_lock);
    return parked;
}

void bh_clock_wait(uint64_t clock_handle, BhTick *out) {
    BhWinClock *clock = out != NULL ? bh_clock_acquire(clock_handle) : NULL;
    if (clock == NULL) {
        return;
    }
    uint64_t index = clock->index;
    uint64_t step_ns = (uint64_t)clock->den * 1000000000ull / (uint64_t)clock->num;
    bool detached = false;
    bool parked = bh_clock_park(clock, &detached);
    if (detached) {
        bh_clock_release(clock);
        return;
    }
    if (parked) {
        uint64_t resumed = (bh_now_ns() - clock->start_ns + step_ns - 1u) / step_ns;
        index = resumed > index ? resumed : index;
    }
    uint64_t target = clock->start_ns + index * step_ns;
    uint64_t before = bh_now_ns();
    uint64_t missed = before > target + step_ns ? (before - target) / step_ns : 0u;
    index += missed;
    target += missed * step_ns;
    bh_win_wait_until(target);
    uint64_t now = bh_now_ns();
    out->index = index;
    out->target_ns = target;
    out->woke_ns = now;
    out->missed = (uint32_t)missed;
    out->flags = 0u;
    clock->index = index + 1u;
    bh_clock_release(clock);
}

uint32_t bh_clock_follow(uint64_t clock_handle, uint64_t source, int64_t guard_ns) {
    (void)source;
    (void)guard_ns;
    BhWinClock *clock = bh_clock_acquire(clock_handle);
    if (clock == NULL) {
        return 0u;
    }
    bh_clock_release(clock);
    return 1u;
}

uint32_t bh_clock_demand(uint64_t clock_handle, uint32_t consumers) {
    BhWinClock *clock = bh_clock_acquire(clock_handle);
    if (clock == NULL) {
        return 0u;
    }
    AcquireSRWLockExclusive(&clock->demand_lock);
    clock->demand = consumers;
    WakeAllConditionVariable(&clock->demand_changed);
    ReleaseSRWLockExclusive(&clock->demand_lock);
    bh_clock_release(clock);
    return 1u;
}

void bh_clock_close(uint64_t clock_handle) {
    BhWinClock *clock = clock_handle != 0u ? bh_clock_detach(clock_handle) : NULL;
    if (clock != NULL) {
        bh_clock_retire(clock);
    }
}

void bh_clocks_close_all(void) {
    BhWinClock *clock = NULL;
    while ((clock = bh_clock_detach(0u)) != NULL) {
        bh_clock_retire(clock);
    }
}
