#include <stdlib.h>
#include <string.h>
#include <wchar.h>
#include "win_internal.h"
#include <aclapi.h>
#include <sddl.h>

#define BH_VCAM_MAGIC 0x53424f42u
#define BH_VCAM_VERSION 1u
#define BH_VCAM_MAX_WIDTH 3840u
#define BH_VCAM_MAX_HEIGHT 2160u
#define BH_VCAM_ACTIVE_NAME L"Local\\BloodyOBS_VCam_Active"
#define BH_VCAM_RING_PREFIX L"Local\\BloodyOBS_VCam_"
#define BH_VCAM_STAGING 2
#define BH_VCAM_RETRY_NS 500000ull

typedef struct BhVcamActive {
    _Atomic uint32_t magic;
    uint32_t version;
    _Atomic uint32_t process;
    uint32_t width;
    uint32_t height;
    uint32_t format;
} BhVcamActive;

typedef struct BhVcamRing {
    _Atomic uint32_t magic;
    uint32_t version;
    uint32_t width;
    uint32_t height;
    uint32_t format;
    uint32_t stride;
    uint32_t buffer_bytes;
    _Atomic uint32_t front;
    _Atomic uint64_t sequence;
    _Atomic uint64_t pts_ns[2];
    uint64_t reserved;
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
    uint32_t stride;
    uint32_t buffer_bytes;
    uint32_t front;
    uint64_t sequence;
    bool claimed;
    int pending;
    int reading;
    uint64_t pending_pts_ns;
    uint64_t handle;
};

static _Atomic uint32_t g_vcam_open;

static void bh_vcam_withdraw(BhVcam *vcam) {
    if (!vcam->claimed) {
        return;
    }
    atomic_store_explicit(&vcam->active->magic, 0u, memory_order_release);
    if (vcam->ring != NULL) {
        atomic_store_explicit(&vcam->ring->magic, 0u, memory_order_release);
    }
    uint32_t holder = GetCurrentProcessId();
    atomic_compare_exchange_strong_explicit(&vcam->active->process, &holder, 0u, memory_order_acq_rel, memory_order_acquire);
    vcam->claimed = false;
}

static void bh_vcam_dispose(void *owner) {
    BhVcam *vcam = (BhVcam *)owner;
    bh_vcam_withdraw(vcam);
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

static bool bh_vcam_owned_by(HANDLE mapping, PSID current_user) {
    PSID owner = NULL;
    PACL dacl = NULL;
    PSECURITY_DESCRIPTOR descriptor = NULL;
    if (GetSecurityInfo(mapping, SE_KERNEL_OBJECT, OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION, &owner, NULL,
                        &dacl, NULL, &descriptor) != ERROR_SUCCESS) {
        return false;
    }
    bool valid = owner != NULL && dacl != NULL && EqualSid(owner, current_user) != FALSE;
    for (DWORD i = 0u; valid && i < dacl->AceCount; ++i) {
        void *entry = NULL;
        if (!GetAce(dacl, i, &entry)) {
            valid = false;
            break;
        }
        PACE_HEADER header = (PACE_HEADER)entry;
        if (header->AceType != ACCESS_ALLOWED_ACE_TYPE) {
            valid = false;
            break;
        }
        ACCESS_ALLOWED_ACE *allowed = (ACCESS_ALLOWED_ACE *)entry;
        valid = EqualSid((PSID)&allowed->SidStart, current_user) != FALSE;
    }
    LocalFree(descriptor);
    return valid;
}

static void *bh_vcam_map(const wchar_t *name, uint64_t bytes, SECURITY_ATTRIBUTES *security, PSID current_user,
                         HANDLE *mapping_out, DWORD *error_out) {
    *error_out = ERROR_SUCCESS;
    HANDLE mapping = CreateFileMappingW(INVALID_HANDLE_VALUE, security, PAGE_READWRITE, (DWORD)(bytes >> 32), (DWORD)bytes, name);
    DWORD created_error = GetLastError();
    if (mapping == NULL) {
        *error_out = created_error;
        return NULL;
    }
    if (created_error == ERROR_ALREADY_EXISTS && !bh_vcam_owned_by(mapping, current_user)) {
        CloseHandle(mapping);
        *error_out = ERROR_ACCESS_DENIED;
        return NULL;
    }
    void *view = MapViewOfFile(mapping, FILE_MAP_ALL_ACCESS, 0, 0, (SIZE_T)bytes);
    if (view == NULL) {
        *error_out = GetLastError();
        CloseHandle(mapping);
        return NULL;
    }
    *mapping_out = mapping;
    return view;
}

static bool bh_vcam_current_user_only(SECURITY_ATTRIBUTES *security, BYTE *sid_storage, DWORD sid_storage_bytes, PSID *sid_out) {
    HANDLE token = NULL;
    if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token)) {
        return false;
    }
    union {
        TOKEN_USER user;
        BYTE bytes[sizeof(TOKEN_USER) + SECURITY_MAX_SID_SIZE];
    } holder;
    DWORD needed = 0u;
    BOOL known = GetTokenInformation(token, TokenUser, &holder, sizeof(holder), &needed);
    CloseHandle(token);
    if (!known || !CopySid(sid_storage_bytes, (PSID)sid_storage, holder.user.User.Sid)) {
        return false;
    }
    *sid_out = (PSID)sid_storage;
    wchar_t *sid = NULL;
    if (!ConvertSidToStringSidW(*sid_out, &sid)) {
        return false;
    }
    wchar_t rule[256];
    swprintf(rule, 256, L"D:P(A;;GA;;;%ls)", sid);
    LocalFree(sid);
    memset(security, 0, sizeof(*security));
    security->nLength = sizeof(*security);
    return ConvertStringSecurityDescriptorToSecurityDescriptorW(rule, SDDL_REVISION_1, &security->lpSecurityDescriptor, NULL) != FALSE;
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

static bool bh_vcam_claim(BhVcamActive *active) {
    uint32_t self = GetCurrentProcessId();
    uint32_t holder = atomic_load_explicit(&active->process, memory_order_acquire);
    for (;;) {
        if (holder != 0u && holder != self && bh_vcam_process_alive(holder)) {
            return false;
        }
        if (atomic_compare_exchange_strong_explicit(&active->process, &holder, self, memory_order_acq_rel, memory_order_acquire)) {
            return true;
        }
    }
}

static bool bh_vcam_publish_secured(BhVcam *vcam, SECURITY_ATTRIBUTES *security, PSID current_user) {
    wchar_t ring_name[64];
    swprintf(ring_name, 64, BH_VCAM_RING_PREFIX L"%lu", (unsigned long)GetCurrentProcessId());
    uint64_t capacity = sizeof(BhVcamRing) + 2ull * vcam->buffer_bytes;
    DWORD error = ERROR_SUCCESS;
    vcam->active = (BhVcamActive *)bh_vcam_map(BH_VCAM_ACTIVE_NAME, sizeof(BhVcamActive), security, current_user,
                                               &vcam->active_mapping, &error);
    if (vcam->active == NULL) {
        bh_win_fail("virtual camera discovery mapping", HRESULT_FROM_WIN32(error));
        return false;
    }
    vcam->claimed = bh_vcam_claim(vcam->active);
    if (!vcam->claimed) {
        bh_common_set_error("virtual camera is already in use by another process");
        return false;
    }
    atomic_store_explicit(&vcam->active->magic, 0u, memory_order_release);
    vcam->ring = (BhVcamRing *)bh_vcam_map(ring_name, capacity, security, current_user, &vcam->ring_mapping, &error);
    if (vcam->ring == NULL) {
        bh_win_fail("virtual camera frame ring, a reader may still hold a smaller one", HRESULT_FROM_WIN32(error));
        return false;
    }
    BhVcamRing *ring = vcam->ring;
    atomic_store_explicit(&ring->magic, 0u, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);
    atomic_store_explicit(&ring->front, 0u, memory_order_relaxed);
    atomic_store_explicit(&ring->sequence, 0u, memory_order_relaxed);
    atomic_store_explicit(&ring->pts_ns[0], 0u, memory_order_relaxed);
    atomic_store_explicit(&ring->pts_ns[1], 0u, memory_order_relaxed);
    ring->version = BH_VCAM_VERSION;
    ring->width = vcam->width;
    ring->height = vcam->height;
    ring->format = BH_IMAGE_FORMAT_BGRA8;
    ring->stride = vcam->stride;
    ring->buffer_bytes = vcam->buffer_bytes;
    atomic_store_explicit(&ring->magic, BH_VCAM_MAGIC, memory_order_release);
    vcam->active->version = BH_VCAM_VERSION;
    vcam->active->width = vcam->width;
    vcam->active->height = vcam->height;
    vcam->active->format = BH_IMAGE_FORMAT_BGRA8;
    atomic_store_explicit(&vcam->active->magic, BH_VCAM_MAGIC, memory_order_release);
    return true;
}

static bool bh_vcam_publish_names(BhVcam *vcam) {
    SECURITY_ATTRIBUTES security;
    BYTE sid_storage[SECURITY_MAX_SID_SIZE];
    PSID current_user = NULL;
    if (!bh_vcam_current_user_only(&security, sid_storage, sizeof(sid_storage), &current_user)) {
        bh_win_fail("virtual camera security descriptor", HRESULT_FROM_WIN32(GetLastError()));
        return false;
    }
    bool published = bh_vcam_publish_secured(vcam, &security, current_user);
    LocalFree(security.lpSecurityDescriptor);
    return published;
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
    ID3D11Device *device = bh_gfx_retain_device();
    HRESULT result = device != NULL ? S_OK : E_NOINTERFACE;
    for (int i = 0; i < BH_VCAM_STAGING && SUCCEEDED(result); ++i) {
        result = ID3D11Device_CreateTexture2D(device, &desc, NULL, &vcam->staging[i]);
    }
    BH_RELEASE(device);
    if (FAILED(result)) {
        bh_win_fail("virtual camera staging texture", result);
    }
    return SUCCEEDED(result);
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
    uint32_t back = vcam->front ^ 1u;
    uint8_t *pixels = (uint8_t *)ring + sizeof(BhVcamRing) + (size_t)back * vcam->buffer_bytes;
    atomic_store_explicit(&ring->sequence, vcam->sequence + 1u, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);
    for (uint32_t row = 0; row < vcam->height; ++row) {
        memcpy(pixels + (size_t)row * vcam->stride, (const uint8_t *)mapped->pData + (size_t)row * mapped->RowPitch, vcam->stride);
    }
    atomic_store_explicit(&ring->pts_ns[back], pts_ns, memory_order_relaxed);
    atomic_store_explicit(&ring->front, back, memory_order_relaxed);
    vcam->front = back;
    vcam->sequence += 2u;
    atomic_store_explicit(&ring->sequence, vcam->sequence, memory_order_release);
}

static bool bh_vcam_drain(BhVcam *vcam) {
    D3D11_MAPPED_SUBRESOURCE mapped;
    bh_gfx_lock();
    int slot = vcam->pending;
    uint64_t pts_ns = vcam->pending_pts_ns;
    if (slot < 0 || bh_gfx_context() == NULL) {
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
    if (bh_gfx_context() != NULL) {
        ID3D11DeviceContext_Unmap(bh_gfx_context(), (ID3D11Resource *)vcam->staging[slot], 0);
    }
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
    vcam->stride = desc->w * 4u;
    vcam->buffer_bytes = desc->w * desc->h * 4u;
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
