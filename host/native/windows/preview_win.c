#include <stdatomic.h>
#include <stdlib.h>
#include "win_internal.h"

#define BH_PREVIEW_CLASS L"BloodyObsPreview"

extern void *ui_win_hwnd_for_host(uint64_t host);

void *bh_win_hwnd_for_host_stub(uint64_t host) {
    (void)host;
    return NULL;
}

#if defined(_WIN32)
#pragma comment(linker, "/alternatename:ui_win_hwnd_for_host=bh_win_hwnd_for_host_stub")
#endif

struct BhPreview {
    HWND window;
    IDXGISwapChain1 *chain;
    ID3D11RenderTargetView *view;
    uint32_t width;
    uint32_t height;
    _Atomic uint32_t wanted_width;
    _Atomic uint32_t wanted_height;
    _Atomic uint32_t visible;
};

static LRESULT CALLBACK bh_preview_procedure(HWND window, UINT message, WPARAM wide, LPARAM narrow) {
    if (message == WM_NCHITTEST) {
        return HTTRANSPARENT;
    }
    if (message == WM_ERASEBKGND) {
        return 1;
    }
    return DefWindowProcW(window, message, wide, narrow);
}

static void bh_preview_register_class(void) {
    WNDCLASSEXW window_class = {0};
    window_class.cbSize = sizeof(window_class);
    window_class.lpfnWndProc = bh_preview_procedure;
    window_class.hInstance = GetModuleHandleW(NULL);
    window_class.lpszClassName = BH_PREVIEW_CLASS;
    RegisterClassExW(&window_class);
}

void bh_preview_destroy(BhPreview *preview) {
    if (preview == NULL) {
        return;
    }
    BH_RELEASE(preview->view);
    BH_RELEASE(preview->chain);
    if (bh_gfx_context() != NULL) {
        ID3D11DeviceContext_ClearState(bh_gfx_context());
        ID3D11DeviceContext_Flush(bh_gfx_context());
    }
    if (preview->window != NULL) {
        if (GetWindowThreadProcessId(preview->window, NULL) == GetCurrentThreadId()) {
            DestroyWindow(preview->window);
        } else {
            PostMessageW(preview->window, WM_CLOSE, 0, 0);
        }
    }
    free(preview);
}

static void bh_preview_discard(BhPreview *preview) {
    bh_gfx_lock();
    bh_preview_destroy(preview);
    bh_gfx_unlock();
}

uint64_t bh_preview_open(uint64_t ui_host, const BhRect *rect_px) {
    if (rect_px == NULL || rect_px->w == 0u || rect_px->h == 0u) {
        bh_common_set_error("preview rectangle is empty");
        return 0u;
    }
    HWND parent = ui_host != 0u ? (HWND)ui_win_hwnd_for_host(ui_host) : NULL;
    if (parent == NULL || !IsWindow(parent)) {
        parent = (HWND)(uintptr_t)ui_host;
    }
    if (parent == NULL || !IsWindow(parent)) {
        bh_common_set_error("preview needs the UI window handle");
        return 0u;
    }
    if (!bh_gfx_ensure_device()) {
        return 0u;
    }
    BhPreview *preview = (BhPreview *)calloc(1, sizeof(BhPreview));
    if (preview == NULL) {
        return 0u;
    }
    bh_preview_register_class();
    preview->window = CreateWindowExW(WS_EX_NOPARENTNOTIFY, BH_PREVIEW_CLASS, L"", WS_CHILD | WS_CLIPSIBLINGS | WS_VISIBLE,
                                      rect_px->x, rect_px->y, (int)rect_px->w, (int)rect_px->h, parent, NULL,
                                      GetModuleHandleW(NULL), NULL);
    if (preview->window == NULL) {
        bh_win_fail("CreateWindowExW", HRESULT_FROM_WIN32(GetLastError()));
        free(preview);
        return 0u;
    }
    SetWindowPos(preview->window, HWND_BOTTOM, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
    preview->width = rect_px->w;
    preview->height = rect_px->h;
    atomic_store_explicit(&preview->wanted_width, rect_px->w, memory_order_relaxed);
    atomic_store_explicit(&preview->wanted_height, rect_px->h, memory_order_relaxed);
    atomic_store_explicit(&preview->visible, 1u, memory_order_release);

    DXGI_SWAP_CHAIN_DESC1 desc = {0};
    desc.Width = rect_px->w;
    desc.Height = rect_px->h;
    desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    desc.SampleDesc.Count = 1;
    desc.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
    desc.BufferCount = 2;
    desc.Scaling = DXGI_SCALING_NONE;
    desc.SwapEffect = DXGI_SWAP_EFFECT_FLIP_DISCARD;
    desc.AlphaMode = DXGI_ALPHA_MODE_IGNORE;
    bh_gfx_lock();
    HRESULT result = IDXGIFactory2_CreateSwapChainForHwnd(bh_gfx_factory(), (IUnknown *)bh_gfx_device(), preview->window, &desc,
                                                          NULL, NULL, &preview->chain);
    if (SUCCEEDED(result)) {
        IDXGIFactory2_MakeWindowAssociation(bh_gfx_factory(), preview->window, DXGI_MWA_NO_ALT_ENTER);
    }
    bh_gfx_unlock();
    if (FAILED(result)) {
        bh_win_fail("CreateSwapChainForHwnd", result);
        bh_preview_discard(preview);
        return 0u;
    }
    uint64_t handle = bh_gfx_add_preview(preview);
    if (handle == 0u) {
        bh_preview_discard(preview);
    }
    return handle;
}

uint32_t bh_preview_place(uint64_t preview_handle, const BhRect *rect_px, uint32_t visible) {
    bh_gfx_lock();
    BhPreview *preview = bh_gfx_preview_of(preview_handle);
    if (preview == NULL || rect_px == NULL) {
        bh_gfx_unlock();
        return 0u;
    }
    bool shown = visible != 0u && rect_px->w != 0u && rect_px->h != 0u;
    if (shown) {
        atomic_store_explicit(&preview->wanted_width, rect_px->w, memory_order_relaxed);
        atomic_store_explicit(&preview->wanted_height, rect_px->h, memory_order_relaxed);
    }
    bool was_shown = atomic_exchange_explicit(&preview->visible, shown ? 1u : 0u, memory_order_acq_rel) != 0u;
    HWND window = preview->window;
    bh_gfx_unlock();
    UINT flags = SWP_NOACTIVATE | SWP_ASYNCWINDOWPOS | (shown ? SWP_SHOWWINDOW : SWP_HIDEWINDOW);
    uint32_t placed =
        SetWindowPos(window, HWND_BOTTOM, rect_px->x, rect_px->y, (int)rect_px->w, (int)rect_px->h, flags) ? 1u : 0u;
    if (was_shown && !shown && !bh_encoders_open()) {
        bh_gfx_trim();
    }
    return placed;
}

uint32_t bh_preview_shown(uint64_t preview_handle) {
    (void)preview_handle;
    return 1u;
}

uint32_t bh_preview_seen(uint64_t preview_handle) {
    (void)preview_handle;
    return 1u;
}

uint32_t bh_gfx_take_preview_return(void) {
    return 0u;
}

void bh_preview_close(uint64_t preview_handle) {
    bh_preview_discard(bh_gfx_take_preview(preview_handle));
}

bool bh_preview_begin_locked(BhPreview *preview, ID3D11RenderTargetView **view_out, uint32_t *width_out, uint32_t *height_out) {
    if (preview == NULL || atomic_load_explicit(&preview->visible, memory_order_acquire) == 0u) {
        return false;
    }
    uint32_t width = atomic_load_explicit(&preview->wanted_width, memory_order_relaxed);
    uint32_t height = atomic_load_explicit(&preview->wanted_height, memory_order_relaxed);
    if (width != preview->width || height != preview->height) {
        BH_RELEASE(preview->view);
        if (FAILED(IDXGISwapChain1_ResizeBuffers(preview->chain, 0, width, height, DXGI_FORMAT_UNKNOWN, 0))) {
            return false;
        }
        preview->width = width;
        preview->height = height;
    }
    if (preview->view == NULL) {
        ID3D11Texture2D *back_buffer = NULL;
        if (FAILED(IDXGISwapChain1_GetBuffer(preview->chain, 0, &IID_ID3D11Texture2D, (void **)&back_buffer))) {
            return false;
        }
        HRESULT result = ID3D11Device_CreateRenderTargetView(bh_gfx_device(), (ID3D11Resource *)back_buffer, NULL, &preview->view);
        ID3D11Texture2D_Release(back_buffer);
        if (FAILED(result)) {
            return false;
        }
    }
    *view_out = preview->view;
    *width_out = preview->width;
    *height_out = preview->height;
    return true;
}

bool bh_preview_present_locked(BhPreview *preview) {
    return SUCCEEDED(IDXGISwapChain1_Present(preview->chain, 0, DXGI_PRESENT_DO_NOT_WAIT));
}
