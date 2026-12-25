#include <stdlib.h>
#include <string.h>
#include "win_internal.h"

#define BH_WGC_BUFFERS 2
#define BH_WGC_PIXEL_FORMAT_BGRA8 87

#define BH_WGC_RETRY_NS 250000000ull
#define BH_WGC_BACKOFF_LIMIT_NS 8000000000ull

#define BH_SLOT_FRAME_POOL_STATICS_CREATE_FREE_THREADED 6u
#define BH_SLOT_FRAME_POOL_TRY_GET_NEXT_FRAME 7u
#define BH_SLOT_FRAME_POOL_CREATE_CAPTURE_SESSION 10u
#define BH_SLOT_FRAME_GET_SURFACE 6u
#define BH_SLOT_FRAME_GET_CONTENT_SIZE 8u
#define BH_SLOT_ITEM_GET_SIZE 7u
#define BH_SLOT_INTEROP_CREATE_FOR_WINDOW 3u
#define BH_SLOT_INTEROP_CREATE_FOR_MONITOR 4u
#define BH_SLOT_SESSION_START_CAPTURE 6u
#define BH_SLOT_SESSION2_PUT_CURSOR_ENABLED 7u
#define BH_SLOT_SESSION3_PUT_BORDER_REQUIRED 7u
#define BH_SLOT_CLOSABLE_CLOSE 6u
#define BH_SLOT_DXGI_ACCESS_GET_INTERFACE 3u

static const GUID bh_iid_item_interop = {0x3628e81b, 0x3cac, 0x4c60, {0xb7, 0xf4, 0x23, 0xce, 0x0e, 0x0c, 0x33, 0x56}};
static const GUID bh_iid_capture_item = {0x79c3f95b, 0x31f7, 0x4ec2, {0xa4, 0x64, 0x63, 0x2e, 0xf5, 0xd3, 0x07, 0x60}};
static const GUID bh_iid_frame_pool_statics2 = {0x589b103f, 0x6bbc, 0x5df5, {0xa9, 0x91, 0x02, 0xe2, 0x8b, 0x3b, 0x66, 0xd5}};
static const GUID bh_iid_session2 = {0x2c39ae40, 0x7d2e, 0x5044, {0x80, 0x4e, 0x8b, 0x67, 0x99, 0xd4, 0xcf, 0x9e}};
static const GUID bh_iid_session3 = {0xf2cdd966, 0x22ae, 0x5ea1, {0x95, 0x96, 0x3a, 0x28, 0x93, 0x44, 0xc3, 0xbe}};
static const GUID bh_iid_closable = {0x30d5a829, 0x7fa4, 0x4026, {0x83, 0xbb, 0xd7, 0x5b, 0xae, 0x4e, 0xa9, 0x9e}};
static const GUID bh_iid_winrt_device = {0xa37624ab, 0x8d5f, 0x4650, {0x9d, 0x3e, 0x9e, 0xae, 0x3d, 0x9b, 0xc6, 0x70}};
static const GUID bh_iid_dxgi_access = {0xa9b3d012, 0x3df2, 0x4ee3, {0xb8, 0xd1, 0x86, 0x95, 0xf4, 0x57, 0xd3, 0xc1}};

typedef HRESULT(WINAPI *BhRoGetActivationFactory)(void *class_id, REFIID iid, void **factory);
typedef HRESULT(WINAPI *BhWindowsCreateString)(PCWSTR source, UINT32 length, void **string);
typedef HRESULT(WINAPI *BhWindowsDeleteString)(void *string);
typedef HRESULT(WINAPI *BhCreateWinrtDevice)(IDXGIDevice *device, void **graphics_device);

typedef HRESULT(STDMETHODCALLTYPE *BhWgcCall)(void *self);
typedef HRESULT(STDMETHODCALLTYPE *BhWgcGet)(void *self, void **out);
typedef HRESULT(STDMETHODCALLTYPE *BhWgcGetSize)(void *self, BhSizeInt32 *out);
typedef HRESULT(STDMETHODCALLTYPE *BhWgcPutByte)(void *self, BYTE value);
typedef HRESULT(STDMETHODCALLTYPE *BhWgcCreateForWindow)(void *self, HWND window, REFIID iid, void **item);
typedef HRESULT(STDMETHODCALLTYPE *BhWgcCreateForMonitor)(void *self, HMONITOR monitor, REFIID iid, void **item);
typedef HRESULT(STDMETHODCALLTYPE *BhWgcCreatePool)(void *self, void *device, int format, INT32 buffers, BhSizeInt32 size,
                                                     void **pool);
typedef HRESULT(STDMETHODCALLTYPE *BhWgcCreateSession)(void *self, void *item, void **session);
typedef HRESULT(STDMETHODCALLTYPE *BhWgcInterface)(void *self, REFIID iid, void **out);

typedef struct BhWgcRuntime {
    BhRoGetActivationFactory factory;
    BhWindowsCreateString create_string;
    BhWindowsDeleteString delete_string;
    BhCreateWinrtDevice create_device;
} BhWgcRuntime;

static void *bh_wgc_method(void *object, uint32_t slot) {
    return (*(void ***)object)[slot];
}

static HRESULT bh_wgc_query(void *object, const GUID *iid, void **out) {
    return IUnknown_QueryInterface((IUnknown *)object, iid, out);
}

static void bh_wgc_release(void **object) {
    if (*object != NULL) {
        IUnknown_Release((IUnknown *)*object);
        *object = NULL;
    }
}

static void bh_wgc_close(void **object) {
    void *closable = NULL;
    if (*object != NULL && SUCCEEDED(bh_wgc_query(*object, &bh_iid_closable, &closable))) {
        ((BhWgcCall)bh_wgc_method(closable, BH_SLOT_CLOSABLE_CLOSE))(closable);
        bh_wgc_release(&closable);
    }
    bh_wgc_release(object);
}

static BOOL CALLBACK bh_wgc_load(PINIT_ONCE once, PVOID parameter, PVOID *context) {
    (void)once;
    (void)context;
    BhWgcRuntime *runtime = (BhWgcRuntime *)parameter;
    HMODULE combase = LoadLibraryExW(L"combase.dll", NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
    HMODULE d3d11 = LoadLibraryExW(L"d3d11.dll", NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (combase != NULL && d3d11 != NULL) {
        runtime->factory = (BhRoGetActivationFactory)(void *)GetProcAddress(combase, "RoGetActivationFactory");
        runtime->create_string = (BhWindowsCreateString)(void *)GetProcAddress(combase, "WindowsCreateString");
        runtime->delete_string = (BhWindowsDeleteString)(void *)GetProcAddress(combase, "WindowsDeleteString");
        runtime->create_device = (BhCreateWinrtDevice)(void *)GetProcAddress(d3d11, "CreateDirect3D11DeviceFromDXGIDevice");
    }
    return TRUE;
}

static const BhWgcRuntime *bh_wgc_runtime(void) {
    static INIT_ONCE once = INIT_ONCE_STATIC_INIT;
    static BhWgcRuntime runtime;
    InitOnceExecuteOnce(&once, bh_wgc_load, &runtime, NULL);
    bool ready = runtime.factory != NULL && runtime.create_string != NULL && runtime.delete_string != NULL &&
                 runtime.create_device != NULL;
    return ready ? &runtime : NULL;
}

HRESULT bh_winrt_factory(const wchar_t *name, const GUID *iid, void **factory) {
    const BhWgcRuntime *runtime = bh_wgc_runtime();
    if (runtime == NULL) {
        return HRESULT_FROM_WIN32(ERROR_PROC_NOT_FOUND);
    }
    void *class_id = NULL;
    HRESULT result = runtime->create_string(name, (UINT32)wcslen(name), &class_id);
    if (SUCCEEDED(result)) {
        result = runtime->factory(class_id, iid, factory);
        runtime->delete_string(class_id);
    }
    return result;
}

HRESULT bh_wgc_item_for_window(HWND window, void **item) {
    void *interop = NULL;
    HRESULT result = bh_winrt_factory(L"Windows.Graphics.Capture.GraphicsCaptureItem", &bh_iid_item_interop, &interop);
    if (SUCCEEDED(result)) {
        result = ((BhWgcCreateForWindow)bh_wgc_method(interop, BH_SLOT_INTEROP_CREATE_FOR_WINDOW))(interop, window,
                                                                                              &bh_iid_capture_item, item);
    }
    bh_wgc_release(&interop);
    return result;
}

HRESULT bh_wgc_item_for_monitor(HMONITOR monitor, void **item) {
    void *interop = NULL;
    HRESULT result = bh_winrt_factory(L"Windows.Graphics.Capture.GraphicsCaptureItem", &bh_iid_item_interop, &interop);
    if (SUCCEEDED(result)) {
        result = ((BhWgcCreateForMonitor)bh_wgc_method(interop, BH_SLOT_INTEROP_CREATE_FOR_MONITOR))(interop, monitor,
                                                                                                &bh_iid_capture_item, item);
    }
    bh_wgc_release(&interop);
    return result;
}

static HRESULT bh_wgc_winrt_device(ID3D11Device *device, void **winrt_device) {
    const BhWgcRuntime *runtime = bh_wgc_runtime();
    if (runtime == NULL) {
        return HRESULT_FROM_WIN32(ERROR_PROC_NOT_FOUND);
    }
    IDXGIDevice *dxgi = NULL;
    void *inspectable = NULL;
    HRESULT result = ID3D11Device_QueryInterface(device, &IID_IDXGIDevice, (void **)&dxgi);
    if (SUCCEEDED(result)) {
        result = runtime->create_device(dxgi, &inspectable);
    }
    BH_RELEASE(dxgi);
    if (SUCCEEDED(result)) {
        result = bh_wgc_query(inspectable, &bh_iid_winrt_device, winrt_device);
    }
    bh_wgc_release(&inspectable);
    return result;
}

static HRESULT bh_wgc_session_option(const BhWgc *capture, const GUID *iid, uint32_t slot, bool enabled) {
    void *options = NULL;
    HRESULT result = bh_wgc_query(capture->session, iid, &options);
    if (SUCCEEDED(result)) {
        result = ((BhWgcPutByte)bh_wgc_method(options, slot))(options, enabled ? 1u : 0u);
        bh_wgc_release(&options);
    }
    return result;
}

HRESULT bh_wgc_start(BhWgc *capture, ID3D11Device *device, bool show_cursor) {
    HRESULT result = S_OK;
    if (capture->size.width <= 0 || capture->size.height <= 0) {
        result = ((BhWgcGetSize)bh_wgc_method(capture->item, BH_SLOT_ITEM_GET_SIZE))(capture->item, &capture->size);
    }
    if (SUCCEEDED(result) && (capture->size.width <= 0 || capture->size.height <= 0)) {
        result = E_BOUNDS;
    }
    if (SUCCEEDED(result)) {
        result = bh_wgc_winrt_device(device, &capture->device);
    }
    void *pools = NULL;
    if (SUCCEEDED(result)) {
        result = bh_winrt_factory(L"Windows.Graphics.Capture.Direct3D11CaptureFramePool", &bh_iid_frame_pool_statics2, &pools);
    }
    if (SUCCEEDED(result)) {
        result = ((BhWgcCreatePool)bh_wgc_method(pools, BH_SLOT_FRAME_POOL_STATICS_CREATE_FREE_THREADED))(
            pools, capture->device, BH_WGC_PIXEL_FORMAT_BGRA8, BH_WGC_BUFFERS, capture->size, &capture->pool);
    }
    bh_wgc_release(&pools);
    if (SUCCEEDED(result)) {
        result = ((BhWgcCreateSession)bh_wgc_method(capture->pool, BH_SLOT_FRAME_POOL_CREATE_CAPTURE_SESSION))(
            capture->pool, capture->item, &capture->session);
    }
    if (SUCCEEDED(result)) {
        HRESULT cursor = bh_wgc_session_option(capture, &bh_iid_session2, BH_SLOT_SESSION2_PUT_CURSOR_ENABLED, show_cursor);
        result = show_cursor ? S_OK : cursor;
    }
    if (SUCCEEDED(result)) {
        (void)bh_wgc_session_option(capture, &bh_iid_session3, BH_SLOT_SESSION3_PUT_BORDER_REQUIRED, false);
        result = ((BhWgcCall)bh_wgc_method(capture->session, BH_SLOT_SESSION_START_CAPTURE))(capture->session);
    }
    return result;
}

void *bh_wgc_latest_frame(BhWgc *capture) {
    void *latest = NULL;
    void *next = NULL;
    while (SUCCEEDED(((BhWgcGet)bh_wgc_method(capture->pool, BH_SLOT_FRAME_POOL_TRY_GET_NEXT_FRAME))(capture->pool, &next)) &&
           next != NULL) {
        bh_wgc_close(&latest);
        latest = next;
        next = NULL;
    }
    return latest;
}

HRESULT bh_wgc_frame_texture(void *frame, ID3D11Texture2D **texture_out, BhSizeInt32 *content_out) {
    void *surface = NULL;
    void *access = NULL;
    HRESULT result = ((BhWgcGetSize)bh_wgc_method(frame, BH_SLOT_FRAME_GET_CONTENT_SIZE))(frame, content_out);
    if (SUCCEEDED(result)) {
        result = ((BhWgcGet)bh_wgc_method(frame, BH_SLOT_FRAME_GET_SURFACE))(frame, &surface);
    }
    if (SUCCEEDED(result)) {
        result = bh_wgc_query(surface, &bh_iid_dxgi_access, &access);
    }
    if (SUCCEEDED(result)) {
        result = ((BhWgcInterface)bh_wgc_method(access, BH_SLOT_DXGI_ACCESS_GET_INTERFACE))(access, &IID_ID3D11Texture2D,
                                                                                           (void **)texture_out);
    }
    bh_wgc_release(&access);
    bh_wgc_release(&surface);
    return result;
}

void bh_wgc_close_frame(void **frame) {
    bh_wgc_close(frame);
}

void bh_wgc_stop(BhWgc *capture) {
    bh_wgc_close(&capture->session);
    bh_wgc_close(&capture->pool);
    bh_wgc_release(&capture->item);
    bh_wgc_release(&capture->device);
    memset(capture, 0, sizeof(*capture));
}

bool bh_wgc_resized(const BhWgc *capture, BhSizeInt32 content) {
    return content.width > 0 && content.height > 0 &&
           (content.width != capture->size.width || content.height != capture->size.height);
}

bool bh_wgc_unsupported(HRESULT result) {
    return result == HRESULT_FROM_WIN32(ERROR_PROC_NOT_FOUND) || result == REGDB_E_CLASSNOTREG || result == E_NOINTERFACE;
}

bool bh_wgc_retry_due(const BhWgcRetry *retry) {
    return bh_now_ns() >= retry->at_ns;
}

bool bh_wgc_settle(BhWgc *capture, BhWgcRetry *retry, HRESULT result) {
    if (SUCCEEDED(result)) {
        *retry = (BhWgcRetry){0};
        return true;
    }
    bh_wgc_stop(capture);
    bh_win_fail("graphics capture", result);
    uint64_t backoff_ns = retry->backoff_ns != 0u ? retry->backoff_ns * 2u : BH_WGC_RETRY_NS;
    retry->backoff_ns = backoff_ns < BH_WGC_BACKOFF_LIMIT_NS ? backoff_ns : BH_WGC_BACKOFF_LIMIT_NS;
    retry->at_ns = bh_now_ns() + retry->backoff_ns;
    return false;
}
