#include <process.h>
#include <stdlib.h>
#include <string.h>
#include "win_internal.h"

#define BH_WORKER_CLOSE_TIMEOUT_MS 3000u

typedef struct BhSource {
    struct BhSource *next_closing;
    uint32_t slot;
    const BhSourceProvider *provider;
    void *impl;
    _Atomic uint32_t users;
    bool opening;
    bool closing;
} BhSource;

static BhSource *g_sources[BH_MAX_SOURCES];
static uint8_t g_slot_used[BH_MAX_SOURCES];
static SRWLOCK g_registry_lock = SRWLOCK_INIT;
static CONDITION_VARIABLE g_source_changed = CONDITION_VARIABLE_INIT;
static uint32_t g_sources_opening;
static _Atomic uint32_t g_active_workers;

static void bh_web_source_destroy(void *impl) {
    bh_web_view_close(impl);
}

static const BhSourceProvider bh_web_provider = {NULL, bh_web_source_destroy, NULL, NULL, NULL, NULL};

static const BhSourceProvider *bh_source_provider(uint32_t kind) {
    static const BhSourceProvider *const providers[] = {
        [BH_SRC_DISPLAY] = &bh_display_provider, [BH_SRC_WINDOW] = &bh_window_provider,
        [BH_SRC_APP] = &bh_app_provider,         [BH_SRC_CAMERA] = &bh_camera_provider,
        [BH_SRC_MEDIA] = &bh_media_provider,     [BH_SRC_IMAGE] = &bh_image_provider,
        [BH_SRC_TEXT] = &bh_text_provider,
    };
    return kind < sizeof(providers) / sizeof(providers[0]) ? providers[kind] : NULL;
}

static uint32_t bh_source_slot_reserve(void) {
    uint32_t reserved = BH_MAX_SOURCES;
    AcquireSRWLockExclusive(&g_registry_lock);
    for (uint32_t i = 0; i < BH_MAX_SOURCES && reserved == BH_MAX_SOURCES; ++i) {
        if (g_slot_used[i] == 0u) {
            g_slot_used[i] = 1u;
            reserved = i;
        }
    }
    ReleaseSRWLockExclusive(&g_registry_lock);
    return reserved;
}

static void bh_source_slot_release(uint32_t slot) {
    bh_common_mailbox_clear(slot);
    AcquireSRWLockExclusive(&g_registry_lock);
    g_slot_used[slot] = 0u;
    ReleaseSRWLockExclusive(&g_registry_lock);
}

static void bh_source_opened(void) {
    AcquireSRWLockExclusive(&g_registry_lock);
    g_sources_opening -= 1u;
    ReleaseSRWLockExclusive(&g_registry_lock);
    WakeAllConditionVariable(&g_source_changed);
}

static BhSource *bh_source_reserve(const BhSourceProvider *provider, bool opening, uint64_t *handle_out) {
    BhSource *source = (BhSource *)calloc(1, sizeof(BhSource));
    if (source == NULL) {
        return NULL;
    }
    source->provider = provider;
    source->slot = bh_source_slot_reserve();
    if (source->slot >= BH_MAX_SOURCES) {
        bh_common_set_error("all source slots are in use");
        free(source);
        return NULL;
    }
    source->opening = opening;
    if (opening) {
        AcquireSRWLockExclusive(&g_registry_lock);
        g_sources_opening += 1u;
        ReleaseSRWLockExclusive(&g_registry_lock);
    }
    *handle_out = bh_handle_add(BH_HANDLE_SOURCE, source);
    if (*handle_out == 0u) {
        if (opening) {
            bh_source_opened();
        }
        bh_source_slot_release(source->slot);
        free(source);
        return NULL;
    }
    return source;
}

static void bh_source_publish_locked(BhSource *source, void *impl) {
    source->impl = impl;
    g_sources[source->slot] = impl != NULL ? source : NULL;
}

static void bh_source_retain(void *object) {
    atomic_fetch_add_explicit(&((BhSource *)object)->users, 1u, memory_order_acq_rel);
}

static BhSource *bh_source_acquire(uint64_t handle) {
    return (BhSource *)bh_handle_acquire(handle, BH_HANDLE_SOURCE, bh_source_retain);
}

static void bh_source_release(BhSource *source) {
    AcquireSRWLockExclusive(&g_registry_lock);
    atomic_fetch_sub_explicit(&source->users, 1u, memory_order_acq_rel);
    ReleaseSRWLockExclusive(&g_registry_lock);
    WakeAllConditionVariable(&g_source_changed);
}

static void bh_source_destroy(BhSource *source) {
    AcquireSRWLockExclusive(&g_registry_lock);
    g_sources[source->slot] = NULL;
    while (atomic_load_explicit(&source->users, memory_order_acquire) != 0u) {
        SleepConditionVariableSRW(&g_source_changed, &g_registry_lock, INFINITE, 0u);
    }
    ReleaseSRWLockExclusive(&g_registry_lock);
    if (source->impl != NULL) {
        source->provider->destroy(source->impl);
    }
    bh_source_slot_release(source->slot);
    free(source);
}

static bool bh_source_claim(BhSource *source) {
    AcquireSRWLockExclusive(&g_registry_lock);
    bool opening = source->opening;
    source->closing = opening;
    ReleaseSRWLockExclusive(&g_registry_lock);
    return !opening;
}

uint64_t bh_source_add_web(void *view, uint32_t *slot_out) {
    uint64_t handle = 0u;
    BhSource *source = bh_source_reserve(&bh_web_provider, false, &handle);
    if (source == NULL) {
        return 0u;
    }
    *slot_out = source->slot;
    AcquireSRWLockExclusive(&g_registry_lock);
    bh_source_publish_locked(source, view);
    ReleaseSRWLockExclusive(&g_registry_lock);
    return handle;
}

uint64_t bh_source_open(const BhSourceDesc *desc, const uint8_t *config, size_t config_len) {
    const BhSourceProvider *provider = desc != NULL ? bh_source_provider(desc->kind) : NULL;
    if (provider == NULL) {
        bh_common_set_error("this source kind is not opened through bh_source_open");
        return 0u;
    }
    if (!bh_gfx_ensure_device()) {
        return 0u;
    }
    uint64_t handle = 0u;
    BhSource *source = bh_source_reserve(provider, true, &handle);
    if (source == NULL) {
        return 0u;
    }
    void *impl = provider->open(desc, config, config_len, source->slot, handle);
    AcquireSRWLockExclusive(&g_registry_lock);
    source->opening = false;
    bool abandoned = source->closing;
    if (abandoned) {
        source->impl = impl;
    } else {
        bh_source_publish_locked(source, impl);
    }
    ReleaseSRWLockExclusive(&g_registry_lock);
    if (abandoned) {
        bh_source_destroy(source);
        bh_source_opened();
        bh_common_set_error("source was closed while it was opening");
        return 0u;
    }
    bh_source_opened();
    if (impl == NULL) {
        bh_source_close(handle);
        return 0u;
    }
    return handle;
}

static void *bh_source_impl(const BhSource *source) {
    AcquireSRWLockShared(&g_registry_lock);
    void *impl = source->opening ? NULL : source->impl;
    ReleaseSRWLockShared(&g_registry_lock);
    return impl;
}

uint32_t bh_source_update(uint64_t source_handle, const uint8_t *config, size_t config_len) {
    BhSource *source = bh_source_acquire(source_handle);
    if (source == NULL) {
        return 0u;
    }
    void *impl = bh_source_impl(source);
    uint32_t updated = 0u;
    if (impl != NULL) {
        updated = source->provider->update != NULL ? source->provider->update(impl, config, config_len) : 1u;
    }
    bh_source_release(source);
    return updated;
}

uint32_t bh_source_active(uint64_t source_handle, uint32_t active) {
    BhSource *source = bh_source_acquire(source_handle);
    if (source == NULL) {
        return 0u;
    }
    AcquireSRWLockExclusive(&g_registry_lock);
    void *impl = source->opening ? NULL : source->impl;
    if (impl != NULL && source->provider->set_active != NULL) {
        source->provider->set_active(impl, active != 0u);
    }
    ReleaseSRWLockExclusive(&g_registry_lock);
    bh_source_release(source);
    return impl != NULL ? 1u : 0u;
}

uint32_t bh_source_starting(uint64_t source_handle) {
    (void)source_handle;
    return 0u;
}

uint64_t bh_source_memory_bytes(uint64_t source_handle) {
    (void)source_handle;
    return 0u;
}

void bh_source_close(uint64_t source_handle) {
    BhSource *source = (BhSource *)bh_handle_take(source_handle, BH_HANDLE_SOURCE);
    if (source != NULL && bh_source_claim(source)) {
        bh_source_destroy(source);
    }
}

static BhSource *bh_sources_stop_all(void) {
    BhSource *stopped = NULL;
    BhSource *source = NULL;
    while ((source = (BhSource *)bh_handle_take_any(BH_HANDLE_SOURCE, NULL)) != NULL) {
        if (!bh_source_claim(source)) {
            continue;
        }
        if (source->impl != NULL && source->provider->stop != NULL) {
            source->provider->stop(source->impl);
        }
        source->next_closing = stopped;
        stopped = source;
    }
    return stopped;
}

void bh_sources_close_all(void) {
    bool opening = true;
    while (opening) {
        BhSource *stopped = bh_sources_stop_all();
        while (stopped != NULL) {
            BhSource *source = stopped;
            stopped = source->next_closing;
            bh_source_destroy(source);
        }
        AcquireSRWLockExclusive(&g_registry_lock);
        opening = g_sources_opening != 0u;
        if (opening) {
            SleepConditionVariableSRW(&g_source_changed, &g_registry_lock, INFINITE, 0u);
        }
        ReleaseSRWLockExclusive(&g_registry_lock);
    }
}

uint64_t bh_sources_latch(BhSourceFrame *frames, size_t cap) {
    AcquireSRWLockExclusive(&g_registry_lock);
    for (uint32_t i = 0; i < BH_MAX_SOURCES; ++i) {
        if (g_sources[i] != NULL && g_sources[i]->provider->poll != NULL) {
            g_sources[i]->provider->poll(g_sources[i]->impl);
        }
    }
    ReleaseSRWLockExclusive(&g_registry_lock);
    bh_web_tick_all(bh_now_ns());
    return bh_common_mailbox_latch_all(frames, cap);
}

void bh_publisher_init(BhPublisher *publisher, uint32_t slot, uint64_t handle, uint32_t flags) {
    memset(publisher, 0, sizeof(*publisher));
    InitializeSRWLock(&publisher->lock);
    publisher->slot = slot;
    publisher->handle = handle;
    publisher->flags = flags;
}

ID3D11Texture2D *bh_publisher_begin(BhPublisher *publisher, uint32_t width, uint32_t height) {
    AcquireSRWLockExclusive(&publisher->lock);
    if (!publisher->retired) {
        if (publisher->texture == 0u || publisher->width != width || publisher->height != height) {
            bh_common_mailbox_clear(publisher->slot);
            bh_gfx_release(publisher->texture);
            publisher->texture = bh_gfx_add_texture(BH_GFX_TEXTURE, width, height, DXGI_FORMAT_B8G8R8A8_UNORM, NULL,
                                                    publisher->flags);
            publisher->width = width;
            publisher->height = height;
        }
        bh_gfx_lock();
        ID3D11Texture2D *texture = bh_gfx_texture_of(publisher->texture);
        if (texture != NULL) {
            return texture;
        }
        bh_gfx_unlock();
    }
    ReleaseSRWLockExclusive(&publisher->lock);
    return NULL;
}

void bh_publisher_end(BhPublisher *publisher, bool publish, uint64_t pts_ns, uint32_t rotation) {
    if (publish) {
        ID3D11DeviceContext_Flush(bh_gfx_context());
    }
    bh_gfx_unlock();
    if (publish) {
        BhSourceFrame frame = {0};
        frame.source = publisher->handle;
        frame.texture = publisher->texture;
        frame.pts_ns = pts_ns;
        frame.seq = ++publisher->sequence;
        frame.width = publisher->width;
        frame.height = publisher->height;
        frame.format = BH_IMAGE_FORMAT_BGRA8;
        frame.rotation = rotation;
        bh_common_mailbox_publish(publisher->slot, &frame);
    }
    ReleaseSRWLockExclusive(&publisher->lock);
}

bool bh_publisher_pixels(BhPublisher *publisher, const uint8_t *pixels, uint32_t row_bytes, uint32_t width, uint32_t height) {
    ID3D11Texture2D *texture = bh_publisher_begin(publisher, width, height);
    if (texture == NULL) {
        return false;
    }
    ID3D11DeviceContext_UpdateSubresource(bh_gfx_context(), (ID3D11Resource *)texture, 0, NULL, pixels, row_bytes, 0);
    bh_publisher_end(publisher, true, bh_now_ns(), 0u);
    return true;
}

void bh_publisher_report(BhPublisher *publisher, uint32_t state, HRESULT result, uint64_t detail) {
    AcquireSRWLockExclusive(&publisher->lock);
    if (!publisher->retired && publisher->reported_state != state) {
        publisher->reported_state = state;
        bh_win_event_detail(BH_EV_SOURCE_STATE, state, publisher->handle, (uint64_t)(uint32_t)result, detail);
    }
    ReleaseSRWLockExclusive(&publisher->lock);
}

void bh_publisher_blank(BhPublisher *publisher) {
    AcquireSRWLockExclusive(&publisher->lock);
    if (!publisher->retired) {
        bh_common_mailbox_clear(publisher->slot);
    }
    ReleaseSRWLockExclusive(&publisher->lock);
}

void bh_publisher_retire(BhPublisher *publisher) {
    AcquireSRWLockExclusive(&publisher->lock);
    publisher->retired = true;
    bh_common_mailbox_clear(publisher->slot);
    bh_gfx_release(publisher->texture);
    publisher->texture = 0u;
    ReleaseSRWLockExclusive(&publisher->lock);
}

static void bh_worker_release(BhWorker *worker) {
    if (atomic_fetch_sub_explicit(&worker->owners, 1, memory_order_acq_rel) != 1) {
        return;
    }
    if (worker->stop != NULL) {
        CloseHandle(worker->stop);
    }
    if (worker->wake != NULL) {
        CloseHandle(worker->wake);
    }
    if (worker->timer != NULL) {
        CloseHandle(worker->timer);
    }
    worker->dispose(worker->owner);
}

bool bh_worker_init(BhWorker *worker, void *owner, void (*run)(void *), void (*dispose)(void *)) {
    memset(worker, 0, sizeof(*worker));
    worker->owner = owner;
    worker->run = run;
    worker->dispose = dispose;
    atomic_store_explicit(&worker->owners, 1, memory_order_relaxed);
    worker->stop = CreateEventW(NULL, TRUE, FALSE, NULL);
    worker->wake = CreateEventW(NULL, FALSE, FALSE, NULL);
    worker->timer = CreateWaitableTimerExW(NULL, NULL, CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, TIMER_ALL_ACCESS);
    if (worker->stop != NULL && worker->wake != NULL && worker->timer != NULL) {
        return true;
    }
    if (worker->stop != NULL) {
        CloseHandle(worker->stop);
    }
    if (worker->wake != NULL) {
        CloseHandle(worker->wake);
    }
    if (worker->timer != NULL) {
        CloseHandle(worker->timer);
    }
    return false;
}

static unsigned __stdcall bh_worker_thread(void *argument) {
    BhWorker *worker = (BhWorker *)argument;
    worker->run(worker->owner);
    bh_worker_release(worker);
    atomic_fetch_sub_explicit(&g_active_workers, 1u, memory_order_acq_rel);
    return 0u;
}

bool bh_worker_start(BhWorker *worker) {
    atomic_store_explicit(&worker->owners, 2, memory_order_relaxed);
    atomic_fetch_add_explicit(&g_active_workers, 1u, memory_order_acq_rel);
    worker->thread = (HANDLE)_beginthreadex(NULL, 0, bh_worker_thread, worker, 0, NULL);
    if (worker->thread == NULL) {
        atomic_fetch_sub_explicit(&g_active_workers, 1u, memory_order_acq_rel);
        atomic_store_explicit(&worker->owners, 1, memory_order_relaxed);
        return false;
    }
    return true;
}

bool bh_worker_wait(BhWorker *worker, uint64_t timeout_ns) {
    HANDLE events[3] = {worker->stop, worker->wake, worker->timer};
    DWORD count = 2u;
    DWORD immediate = INFINITE;
    if (timeout_ns == 0u) {
        immediate = 0u;
    } else if (timeout_ns != UINT64_MAX) {
        LARGE_INTEGER due;
        due.QuadPart = -(LONGLONG)(timeout_ns / 100u + 1u);
        if (SetWaitableTimer(worker->timer, &due, 0, NULL, NULL, FALSE)) {
            count = 3u;
        } else {
            immediate = (DWORD)(timeout_ns / 1000000u);
        }
    }
    DWORD waited = WaitForMultipleObjects(count, events, FALSE, immediate);
    return waited != WAIT_OBJECT_0 && waited != WAIT_FAILED;
}

bool bh_worker_stopping(const BhWorker *worker) {
    return WaitForSingleObject(worker->stop, 0u) == WAIT_OBJECT_0;
}

void bh_worker_wake(BhWorker *worker) {
    SetEvent(worker->wake);
}

uint32_t bh_workers_active(void) {
    return atomic_load_explicit(&g_active_workers, memory_order_acquire);
}

void bh_worker_stop(BhWorker *worker) {
    if (worker->close_deadline_ms == 0u) {
        worker->close_deadline_ms = GetTickCount64() + BH_WORKER_CLOSE_TIMEOUT_MS;
        SetEvent(worker->stop);
    }
}

static bool bh_worker_join(HANDLE thread, ULONGLONG deadline_ms) {
    for (;;) {
        ULONGLONG now = GetTickCount64();
        DWORD remaining_ms = now < deadline_ms ? (DWORD)(deadline_ms - now) : 0u;
        DWORD waited = MsgWaitForMultipleObjectsEx(1u, &thread, remaining_ms, QS_SENDMESSAGE, 0u);
        if (waited != WAIT_OBJECT_0 + 1u) {
            return waited == WAIT_OBJECT_0;
        }
        MSG message;
        PeekMessageW(&message, NULL, 0u, 0u, PM_NOREMOVE | PM_QS_SENDMESSAGE);
        if (remaining_ms == 0u) {
            return WaitForSingleObject(thread, 0u) == WAIT_OBJECT_0;
        }
    }
}

void bh_worker_close(BhWorker *worker) {
    if (worker->thread != NULL) {
        bh_worker_stop(worker);
        if (!bh_worker_join(worker->thread, worker->close_deadline_ms)) {
            bh_common_set_error("a source thread is blocked by another program and was detached");
        }
        CloseHandle(worker->thread);
        worker->thread = NULL;
    }
    bh_worker_release(worker);
}
