#include <stdlib.h>
#include <string.h>
#include <wchar.h>
#include "win_internal.h"
#include "bloody_plugin.h"

#define BH_FX_PATH_CAP 4096
#define BH_FX_MAX_CHANNELS 2u
#define BH_FX_MIN_RATE 8000u
#define BH_FX_MAX_RATE 384000u

typedef enum BhFxLibraryState {
    BH_FX_LOADING = 1,
    BH_FX_READY = 2,
    BH_FX_UNLOADING = 3
} BhFxLibraryState;

typedef struct BhFxIdentity {
    bool valid;
    DWORD volume;
    DWORD index_high;
    DWORD index_low;
} BhFxIdentity;

typedef struct BhFxLibrary {
    struct BhFxLibrary *next;
    wchar_t *path;
    wchar_t *normalized;
    BhFxIdentity identity;
    HMODULE module;
    BobsPluginExport exported;
    uint32_t users;
    BhFxLibraryState state;
} BhFxLibrary;

typedef struct BhFxEffect {
    struct BhFxEffect *next;
    uint64_t handle;
    uint32_t users;
    uint32_t channels;
    BhFxLibrary *library;
    void *filter;
    SRWLOCK lock;
} BhFxEffect;

static SRWLOCK g_fx_lock = SRWLOCK_INIT;
static CONDITION_VARIABLE g_fx_changed = CONDITION_VARIABLE_INIT;
static BhFxLibrary *g_fx_libraries;
static BhFxEffect *g_fx_effects;
static uint64_t g_fx_last_handle;

static void bh_fx_log(void *context, uint32_t level, const char *message) {
    (void)context;
    if (level >= BOBS_LOG_WARNING && message != NULL) {
        OutputDebugStringA(message);
    }
}

static const BobsPluginHost g_fx_host = {sizeof(BobsPluginHost), BOBS_PLUGIN_ABI_VERSION, NULL, bh_fx_log, bh_now_ns};

static bool bh_fx_resolve(const uint8_t *path, size_t len, wchar_t **path_out, wchar_t **normalized_out,
                          BhFxIdentity *identity_out, bool *out_of_memory) {
    *path_out = NULL;
    *normalized_out = NULL;
    memset(identity_out, 0, sizeof(*identity_out));
    *out_of_memory = false;
    if (path == NULL || len == 0u || len >= BH_FX_PATH_CAP || memchr(path, 0, len) != NULL) {
        return false;
    }
    wchar_t wide[BH_FX_PATH_CAP];
    int written = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, (const char *)path, (int)len, wide, BH_FX_PATH_CAP - 1);
    if (written <= 0) {
        return false;
    }
    wide[written] = L'\0';
    wchar_t full[BH_FX_PATH_CAP];
    DWORD length = GetFullPathNameW(wide, BH_FX_PATH_CAP, full, NULL);
    if (length == 0u || length >= BH_FX_PATH_CAP) {
        return false;
    }
    wchar_t *normalized = NULL;
    HANDLE file = CreateFileW(full, 0u, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL, OPEN_EXISTING,
                              FILE_ATTRIBUTE_NORMAL, NULL);
    if (file != INVALID_HANDLE_VALUE) {
        BY_HANDLE_FILE_INFORMATION info;
        if (GetFileInformationByHandle(file, &info) && (info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) == 0u) {
            identity_out->valid = true;
            identity_out->volume = info.dwVolumeSerialNumber;
            identity_out->index_high = info.nFileIndexHigh;
            identity_out->index_low = info.nFileIndexLow;
        }
        if (!identity_out->valid) {
            wchar_t resolved[BH_FX_PATH_CAP];
            DWORD resolved_len = GetFinalPathNameByHandleW(file, resolved, BH_FX_PATH_CAP, FILE_NAME_NORMALIZED);
            if (resolved_len != 0u && resolved_len < BH_FX_PATH_CAP) {
                normalized = _wcsdup(resolved);
                if (normalized == NULL) {
                    CloseHandle(file);
                    *out_of_memory = true;
                    return false;
                }
            }
        }
        CloseHandle(file);
    }
    wchar_t *copy = _wcsdup(full);
    if (copy == NULL) {
        free(normalized);
        *out_of_memory = true;
        return false;
    }
    *path_out = copy;
    *normalized_out = normalized;
    return true;
}

static void bh_fx_library_unload(BhFxLibrary *library) {
    if (library->exported.shutdown != NULL) {
        library->exported.shutdown();
    }
    FreeLibrary(library->module);
    library->module = NULL;
}

static bool bh_fx_library_load(BhFxLibrary *library) {
    library->module = LoadLibraryExW(library->path, NULL, LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_DEFAULT_DIRS);
    if (library->module == NULL) {
        return false;
    }
    BobsPluginEntryFn entry = (BobsPluginEntryFn)(void *)GetProcAddress(library->module, BOBS_PLUGIN_ENTRY_SYMBOL);
    memset(&library->exported, 0, sizeof(library->exported));
    library->exported.struct_size = sizeof(library->exported);
    if (entry == NULL || entry(&g_fx_host, &library->exported) == 0u) {
        FreeLibrary(library->module);
        library->module = NULL;
        return false;
    }
    if (library->exported.struct_size < sizeof(BobsPluginExport) ||
        library->exported.manifest.abi_version != BOBS_PLUGIN_ABI_VERSION) {
        FreeLibrary(library->module);
        library->module = NULL;
        return false;
    }
    const BobsAudioFilterVtable *filter = library->exported.audio_filter;
    if ((library->exported.manifest.kind_mask & BOBS_PLUG_AUDIO_FILTER) == 0u || filter == NULL || filter->create == NULL ||
        filter->process_interleaved_f32 == NULL || filter->destroy == NULL) {
        bh_fx_library_unload(library);
        return false;
    }
    return true;
}

static BhFxLibrary *bh_fx_library_find_locked(const wchar_t *path, const wchar_t *normalized, const BhFxIdentity *identity) {
    BhFxLibrary *library = g_fx_libraries;
    const wchar_t *lookup_path = normalized != NULL ? normalized : path;
    while (library != NULL) {
        bool same_identity = identity->valid && library->identity.valid && identity->volume == library->identity.volume &&
                             identity->index_high == library->identity.index_high &&
                             identity->index_low == library->identity.index_low;
        const wchar_t *existing_path = library->normalized != NULL ? library->normalized : library->path;
        bool same_path = (!identity->valid || !library->identity.valid) && _wcsicmp(existing_path, lookup_path) == 0;
        if (same_identity || same_path) {
            return library;
        }
        library = library->next;
    }
    return NULL;
}

static void bh_fx_library_unlink_locked(const BhFxLibrary *library) {
    BhFxLibrary **link = &g_fx_libraries;
    while (*link != NULL && *link != library) {
        link = &(*link)->next;
    }
    if (*link != NULL) {
        *link = library->next;
    }
}

static void bh_fx_library_free(BhFxLibrary *library) {
    free(library->normalized);
    free(library->path);
    free(library);
}

static BhFxLibrary *bh_fx_library_retain(wchar_t *path, wchar_t *normalized, const BhFxIdentity *identity,
                                         bool *out_of_memory) {
    *out_of_memory = false;
    AcquireSRWLockExclusive(&g_fx_lock);
    BhFxLibrary *library = NULL;
    while ((library = bh_fx_library_find_locked(path, normalized, identity)) != NULL && library->state != BH_FX_READY) {
        SleepConditionVariableSRW(&g_fx_changed, &g_fx_lock, INFINITE, 0u);
    }
    if (library != NULL) {
        library->users += 1u;
        ReleaseSRWLockExclusive(&g_fx_lock);
        free(normalized);
        free(path);
        return library;
    }
    library = (BhFxLibrary *)calloc(1, sizeof(BhFxLibrary));
    if (library == NULL) {
        ReleaseSRWLockExclusive(&g_fx_lock);
        free(normalized);
        free(path);
        *out_of_memory = true;
        return NULL;
    }
    library->path = path;
    library->normalized = normalized;
    library->identity = *identity;
    library->users = 1u;
    library->state = BH_FX_LOADING;
    library->next = g_fx_libraries;
    g_fx_libraries = library;
    ReleaseSRWLockExclusive(&g_fx_lock);
    bool loaded = bh_fx_library_load(library);
    AcquireSRWLockExclusive(&g_fx_lock);
    if (loaded) {
        library->state = BH_FX_READY;
    } else {
        bh_fx_library_unlink_locked(library);
    }
    ReleaseSRWLockExclusive(&g_fx_lock);
    WakeAllConditionVariable(&g_fx_changed);
    if (!loaded) {
        bh_fx_library_free(library);
        return NULL;
    }
    return library;
}

static void bh_fx_library_release(BhFxLibrary *library) {
    AcquireSRWLockExclusive(&g_fx_lock);
    bool last = --library->users == 0u;
    if (last) {
        library->state = BH_FX_UNLOADING;
    }
    ReleaseSRWLockExclusive(&g_fx_lock);
    if (!last) {
        return;
    }
    bh_fx_library_unload(library);
    AcquireSRWLockExclusive(&g_fx_lock);
    bh_fx_library_unlink_locked(library);
    ReleaseSRWLockExclusive(&g_fx_lock);
    WakeAllConditionVariable(&g_fx_changed);
    bh_fx_library_free(library);
}

static BhFxEffect *bh_fx_acquire(uint64_t handle) {
    AcquireSRWLockExclusive(&g_fx_lock);
    BhFxEffect *effect = g_fx_effects;
    while (effect != NULL && effect->handle != handle) {
        effect = effect->next;
    }
    if (effect != NULL) {
        effect->users += 1u;
    }
    ReleaseSRWLockExclusive(&g_fx_lock);
    if (effect != NULL) {
        AcquireSRWLockExclusive(&effect->lock);
    }
    return effect;
}

static void bh_fx_release(BhFxEffect *effect) {
    ReleaseSRWLockExclusive(&effect->lock);
    AcquireSRWLockExclusive(&g_fx_lock);
    effect->users -= 1u;
    ReleaseSRWLockExclusive(&g_fx_lock);
    WakeAllConditionVariable(&g_fx_changed);
}

uint64_t bh_win_fx_open_plugin(const uint8_t *path, size_t len, uint32_t rate, uint32_t channels) {
    if (rate < BH_FX_MIN_RATE || rate > BH_FX_MAX_RATE || channels == 0u || channels > BH_FX_MAX_CHANNELS) {
        bh_common_set_error("audio effects take 1 or 2 channels at 8 to 384 kHz");
        return 0u;
    }
    wchar_t *canonical = NULL;
    wchar_t *normalized = NULL;
    BhFxIdentity identity = {0};
    bool out_of_memory = false;
    if (!bh_fx_resolve(path, len, &canonical, &normalized, &identity, &out_of_memory)) {
        bh_common_set_error(out_of_memory ? "out of memory resolving plugin path"
                                          : "plugin path is missing, too long or not UTF-8");
        return 0u;
    }
    bh_win_prepare();
    BhFxLibrary *library = bh_fx_library_retain(canonical, normalized, &identity, &out_of_memory);
    if (library == NULL) {
        bh_common_set_error(out_of_memory ? "out of memory loading audio filter plugin"
                                          : "not a loadable Bloody-OBS audio filter plugin");
        return 0u;
    }
    BhFxEffect *effect = (BhFxEffect *)calloc(1, sizeof(BhFxEffect));
    if (effect == NULL) {
        bh_fx_library_release(library);
        bh_common_set_error("out of memory allocating audio filter effect");
        return 0u;
    }
    void *filter = library->exported.audio_filter->create(rate, channels);
    if (filter == NULL) {
        free(effect);
        bh_fx_library_release(library);
        bh_common_set_error("the plugin refused to create a filter for this format");
        return 0u;
    }
    effect->library = library;
    effect->filter = filter;
    effect->channels = channels;
    InitializeSRWLock(&effect->lock);
    AcquireSRWLockExclusive(&g_fx_lock);
    uint64_t handle = ++g_fx_last_handle;
    effect->handle = handle;
    effect->next = g_fx_effects;
    g_fx_effects = effect;
    ReleaseSRWLockExclusive(&g_fx_lock);
    return handle;
}

uint32_t bh_win_fx_set_param(uint64_t handle, uint32_t parameter, float value) {
    BhFxEffect *effect = bh_fx_acquire(handle);
    if (effect == NULL) {
        return 0u;
    }
    const BobsAudioFilterVtable *table = effect->library->exported.audio_filter;
    uint32_t accepted = table->set_param_f32 != NULL ? table->set_param_f32(effect->filter, parameter, value) : 0u;
    bh_fx_release(effect);
    return accepted;
}

uint32_t bh_win_fx_process(uint64_t handle, float *pcm, uint32_t frames) {
    BhFxEffect *effect = pcm != NULL ? bh_fx_acquire(handle) : NULL;
    if (effect == NULL) {
        return 0u;
    }
    effect->library->exported.audio_filter->process_interleaved_f32(effect->filter, pcm, frames);
    bh_fx_release(effect);
    return 1u;
}

uint64_t bh_win_fx_save_state(uint64_t handle, uint8_t *out, size_t cap) {
    BhFxEffect *effect = bh_fx_acquire(handle);
    if (effect == NULL) {
        return 0u;
    }
    const BobsAudioFilterVtable *table = effect->library->exported.audio_filter;
    uint64_t size = table->save_state != NULL ? table->save_state(effect->filter, out, out != NULL ? cap : 0u) : 0u;
    bh_fx_release(effect);
    return size;
}

uint32_t bh_win_fx_load_state(uint64_t handle, const uint8_t *state, size_t len) {
    BhFxEffect *effect = state != NULL && len != 0u ? bh_fx_acquire(handle) : NULL;
    if (effect == NULL) {
        return 0u;
    }
    const BobsAudioFilterVtable *table = effect->library->exported.audio_filter;
    uint32_t restored = table->restore_state != NULL ? table->restore_state(effect->filter, state, len) : 0u;
    bh_fx_release(effect);
    return restored;
}

static BhFxEffect *bh_fx_detach_locked(uint64_t handle) {
    BhFxEffect **link = &g_fx_effects;
    while (*link != NULL && handle != 0u && (*link)->handle != handle) {
        link = &(*link)->next;
    }
    BhFxEffect *effect = *link;
    if (effect != NULL) {
        *link = effect->next;
    }
    return effect;
}

static bool bh_fx_close_one(uint64_t handle) {
    AcquireSRWLockExclusive(&g_fx_lock);
    BhFxEffect *effect = bh_fx_detach_locked(handle);
    while (effect != NULL && effect->users != 0u) {
        SleepConditionVariableSRW(&g_fx_changed, &g_fx_lock, INFINITE, 0u);
    }
    ReleaseSRWLockExclusive(&g_fx_lock);
    if (effect == NULL) {
        return false;
    }
    effect->library->exported.audio_filter->destroy(effect->filter);
    bh_fx_library_release(effect->library);
    free(effect);
    return true;
}

void bh_win_fx_close(uint64_t handle) {
    if (handle != 0u) {
        bh_fx_close_one(handle);
    }
}

void bh_win_fx_close_all(void) {
    while (bh_fx_close_one(0u)) {
    }
}
