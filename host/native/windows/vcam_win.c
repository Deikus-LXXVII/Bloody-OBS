#include <stdlib.h>
#include <string.h>
#include <wchar.h>
#include "win_internal.h"

#define BH_VCAM_MAGIC 0x53424f42u
#define BH_VCAM_VERSION 1u
#define BH_VCAM_MAX_WIDTH 3840u
#define BH_VCAM_MAX_HEIGHT 2160u
#define BH_VCAM_ACTIVE_NAME L"Local\\BloodyOBS_VCam_Active"
#define BH_VCAM_RING_PREFIX L"Local\\BloodyOBS_VCam_"
#define BH_VCAM_STAGING 2
#define BH_VCAM_RETRY_NS 500000ull

typedef struct BhVcamActive {
    uint32_t magic;
    uint32_t version;
    uint32_t process;
    uint32_t width;
    uint32_t height;
    uint32_t format;
} BhVcamActive;

typedef struct BhVcamRing {
    uint32_t magic;
    uint32_t version;
    uint32_t width;
    uint32_t height;
    uint32_t format;
    uint32_t stride;
    uint32_t buffer_bytes;
    _Atomic uint32_t front;
    _Atomic uint64_t sequence;
    uint64_t pts_ns;
    uint64_t reserved[2];
} BhVcamRing;

_Static_assert(sizeof(BhVcamRing) == 64, "BhVcamRing: size");

struct BhVcam {
    BhWorker worker;
    HANDLE active_mapping;
    HANDLE ring_mapping;
    BhVcamActive *active;
    BhVcamRing *ring;
    ID3D11Texture2D *staging[BH_VCAM_STAGING];
    uint32_t width;
    uint32_t height;
    int pending;
    int reading;
    uint64_t pending_pts_ns;
    uint64_t handle;
};

static _Atomic uint32_t g_vcam_open;

static void bh_vcam_dispose(void *owner) {
    BhVcam *vcam = (BhVcam *)owner;
    for (int i = 0; i < BH_VCAM_STAGING; ++i) {
        BH_RELEASE(vcam->staging[i]);
    }
    if (vcam->active != NULL) {
        UnmapViewOfFile(vcam->active);
    }
    if (vcam->ring != NULL) {
        UnmapViewOfFile(vcam->ring);
    }
    if (vcam->active_mapping != NULL) {
        CloseHandle(vcam->active_mapping);
    }
    if (vcam->ring_mapping != NULL) {
        CloseHandle(vcam->ring_mapping);
    }
    free(vcam);
    atomic_store_explicit(&g_vcam_open, 0u, memory_order_release);
}

static void *bh_vcam_map(const wchar_t *name, uint64_t bytes, HANDLE *mapping_out) {
    *mapping_out = CreateFileMappingW(INVALID_HANDLE_VALUE, NULL, PAGE_READWRITE, (DWORD)(bytes >> 32), (DWORD)bytes, name);
    return *mapping_out != NULL ? MapViewOfFile(*mapping_out, FILE_MAP_ALL_ACCESS, 0, 0, (SIZE_T)bytes) : NULL;
}

static bool bh_vcam_process_alive(uint32_t process) {
    HANDLE handle = OpenProcess(SYNCHRONIZE, FALSE, process);
    if (handle == NULL) {
        return GetLastError() == ERROR_ACCESS_DENIED;
    }
    bool alive = WaitForSingleObject(handle, 0) == WAIT_TIMEOUT;
    CloseHandle(handle);
    return alive;
}

static bool bh_vcam_publish_names(BhVcam *vcam) {
    wchar_t ring_name[64];
    swprintf(ring_name, 64, BH_VCAM_RING_PREFIX L"%lu", (unsigned long)GetCurrentProcessId());
    uint64_t capacity = sizeof(BhVcamRing) + 2ull * BH_VCAM_MAX_WIDTH * BH_VCAM_MAX_HEIGHT * 4u;
    vcam->active = (BhVcamActive *)bh_vcam_map(BH_VCAM_ACTIVE_NAME, sizeof(BhVcamActive), &vcam->active_mapping);
    if (vcam->active == NULL) {
        bh_win_fail("virtual camera discovery mapping", HRESULT_FROM_WIN32(GetLastError()));
        return false;
    }
    if (vcam->active->magic == BH_VCAM_MAGIC && vcam->active->process != 0u &&
        vcam->active->process != GetCurrentProcessId() && bh_vcam_process_alive(vcam->active->process)) {
        bh_common_set_error("virtual camera is already in use by another process");
        return false;
    }
    vcam->ring = (BhVcamRing *)bh_vcam_map(ring_name, capacity, &vcam->ring_mapping);
    if (vcam->ring == NULL) {
        bh_win_fail("virtual camera frame ring", HRESULT_FROM_WIN32(GetLastError()));
        return false;
    }
    vcam->ring->version = BH_VCAM_VERSION;
    vcam->ring->width = vcam->width;
    vcam->ring->height = vcam->height;
    vcam->ring->format = BH_IMAGE_FORMAT_BGRA8;
    vcam->ring->stride = vcam->width * 4u;
    vcam->ring->buffer_bytes = vcam->width * vcam->height * 4u;
    vcam->ring->magic = BH_VCAM_MAGIC;
    vcam->active->version = BH_VCAM_VERSION;
    vcam->active->width = vcam->width;
    vcam->active->height = vcam->height;
    vcam->active->format = BH_IMAGE_FORMAT_BGRA8;
    vcam->active->process = GetCurrentProcessId();
    vcam->active->magic = BH_VCAM_MAGIC;
    return true;
}

static bool bh_vcam_create_staging(BhVcam *vcam) {
    D3D11_TEXTURE2D_DESC desc = {0};
    desc.Width = vcam->width;
    desc.Height = vcam->height;
    desc.MipLevels = 1;
    desc.ArraySize = 1;
    desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    desc.SampleDesc.Count = 1;
    desc.Usage = D3D11_USAGE_STAGING;
    desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    for (int i = 0; i < BH_VCAM_STAGING; ++i) {
        HRESULT result = ID3D11Device_CreateTexture2D(bh_gfx_device(), &desc, NULL, &vcam->staging[i]);
        if (FAILED(result)) {
            bh_win_fail("virtual camera staging texture", result);
            return false;
        }
    }
    return true;
}

void bh_vcam_frame_locked(BhVcam *vcam, ID3D11Texture2D *source, uint64_t pts_ns) {
    int slot = vcam->reading == 0 ? 1 : 0;
    ID3D11DeviceContext_CopyResource(bh_gfx_context(), (ID3D11Resource *)vcam->staging[slot], (ID3D11Resource *)source);
    vcam->pending = slot;
    vcam->pending_pts_ns = pts_ns;
    bh_worker_wake(&vcam->worker);
}

static void bh_vcam_write(BhVcam *vcam, const D3D11_MAPPED_SUBRESOURCE *mapped, uint64_t pts_ns) {
    BhVcamRing *ring = vcam->ring;
    uint32_t back = atomic_load_explicit(&ring->front, memory_order_relaxed) ^ 1u;
    uint8_t *pixels = (uint8_t *)ring + sizeof(BhVcamRing) + (size_t)back * ring->buffer_bytes;
    atomic_thread_fence(memory_order_seq_cst);
    for (uint32_t row = 0; row < vcam->height; ++row) {
        memcpy(pixels + (size_t)row * ring->stride, (const uint8_t *)mapped->pData + (size_t)row * mapped->RowPitch, ring->stride);
    }
    ring->pts_ns = pts_ns;
    atomic_store_explicit(&ring->front, back, memory_order_release);
    atomic_fetch_add_explicit(&ring->sequence, 1u, memory_order_release);
}

static bool bh_vcam_drain(BhVcam *vcam) {
    D3D11_MAPPED_SUBRESOURCE mapped;
    bh_gfx_lock();
    int slot = vcam->pending;
    uint64_t pts_ns = vcam->pending_pts_ns;
    if (slot < 0) {
        bh_gfx_unlock();
        return true;
    }
    HRESULT result = ID3D11DeviceContext_Map(bh_gfx_context(), (ID3D11Resource *)vcam->staging[slot], 0, D3D11_MAP_READ,
                                             D3D11_MAP_FLAG_DO_NOT_WAIT, &mapped);
    if (result == DXGI_ERROR_WAS_STILL_DRAWING) {
        bh_gfx_unlock();
        return false;
    }
    vcam->pending = -1;
    vcam->reading = SUCCEEDED(result) ? slot : -1;
    bh_gfx_unlock();
    if (FAILED(result)) {
        bh_win_fail("virtual camera readback", result);
        return true;
    }
    bh_vcam_write(vcam, &mapped, pts_ns);
    bh_gfx_lock();
    ID3D11DeviceContext_Unmap(bh_gfx_context(), (ID3D11Resource *)vcam->staging[slot], 0);
    vcam->reading = -1;
    bh_gfx_count_readback((uint64_t)vcam->width * vcam->height * 4u);
    bh_gfx_unlock();
    return true;
}

static void bh_vcam_run(void *owner) {
    BhVcam *vcam = (BhVcam *)owner;
    uint64_t pause_ns = UINT64_MAX;
    while (bh_worker_wait(&vcam->worker, pause_ns)) {
        pause_ns = bh_vcam_drain(vcam) ? UINT64_MAX : BH_VCAM_RETRY_NS;
    }
}

static void bh_vcam_destroy(BhVcam *vcam) {
    if (vcam->active != NULL && vcam->active->process == GetCurrentProcessId()) {
        vcam->active->magic = 0u;
        vcam->active->process = 0u;
    }
    bh_worker_close(&vcam->worker);
}

uint64_t bh_vcam_open(const BhTargetDesc *desc) {
    if (desc == NULL || desc->kind != BH_TARGET_VCAM || desc->w == 0u || desc->h == 0u || desc->w > BH_VCAM_MAX_WIDTH ||
        desc->h > BH_VCAM_MAX_HEIGHT) {
        bh_common_set_error("virtual camera needs a vcam target descriptor up to 3840x2160");
        return 0u;
    }
    if (!bh_gfx_ensure_device()) {
        return 0u;
    }
    if (atomic_exchange_explicit(&g_vcam_open, 1u, memory_order_acq_rel) != 0u) {
        bh_common_set_error("virtual camera is already open");
        return 0u;
    }
    BhVcam *vcam = (BhVcam *)calloc(1, sizeof(BhVcam));
    if (vcam == NULL || !bh_worker_init(&vcam->worker, vcam, bh_vcam_run, bh_vcam_dispose)) {
        free(vcam);
        atomic_store_explicit(&g_vcam_open, 0u, memory_order_release);
        return 0u;
    }
    vcam->width = desc->w;
    vcam->height = desc->h;
    vcam->pending = -1;
    vcam->reading = -1;
    if (!bh_vcam_create_staging(vcam) || !bh_vcam_publish_names(vcam) || !bh_worker_start(&vcam->worker)) {
        bh_vcam_destroy(vcam);
        return 0u;
    }
    vcam->handle = bh_gfx_add_vcam(vcam, vcam->width, vcam->height);
    if (vcam->handle == 0u) {
        bh_vcam_destroy(vcam);
        return 0u;
    }
    return vcam->handle;
}

void bh_vcam_close(uint64_t handle) {
    BhVcam *vcam = bh_gfx_take_vcam(handle);
    if (vcam != NULL) {
        bh_vcam_destroy(vcam);
    }
}

void bh_vcam_close_all(void) {
    BhVcam *vcam = NULL;
    while (bh_gfx_take_any_vcam(&vcam) != 0u) {
        bh_vcam_destroy(vcam);
    }
}
