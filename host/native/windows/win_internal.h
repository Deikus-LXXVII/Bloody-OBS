#ifndef BLOODY_HOST_WIN_INTERNAL_H
#define BLOODY_HOST_WIN_INTERNAL_H

#include <windows.h>
#include <d3d11_4.h>
#include <dxgi1_6.h>
#include <mfapi.h>
#include <mfidl.h>
#include <mftransform.h>
#include <stdbool.h>
#include <stdint.h>
#include "bloody_host.h"
#include "rings.h"

#define BH_HANDLE_SLOTS 1024u
#define BH_PACKET_FLAG_KEYFRAME 1u
#define BH_ENUM_AUDIO_BASE 0x100u
#define BH_VENC_OP_KEYFRAME 1u
#define BH_VENC_OP_BITRATE_KBPS 2u
#define BH_VENC_OP_DRAIN 3u
#define BH_SOURCE_STATE_ACTIVE 1u
#define BH_SOURCE_STATE_UNAVAILABLE 2u
#define BH_TEXTURE_PREMULTIPLIED 1u
#define BH_TEXTURE_OPAQUE 2u
#define BH_TEXTURE_FLIP_Y 4u
#define BH_PASS_PROBE_TEXEL 0x80000000u
#define BH_EV_TEXEL_PROBE 0x100u
#define BH_IMAGE_FORMAT_RGBA8 0u
#define BH_IMAGE_FORMAT_BGRA8 1u

#define BH_RELEASE(object) \
    do { \
        if ((object) != NULL) { \
            (object)->lpVtbl->Release(object); \
            (object) = NULL; \
        } \
    } while (0)

typedef enum BhHandleKind {
    BH_HANDLE_FREE = 0,
    BH_HANDLE_GFX = 1,
    BH_HANDLE_SOURCE = 2,
    BH_HANDLE_AUDIO = 3,
    BH_HANDLE_VIDEO_ENCODER = 4,
    BH_HANDLE_AUDIO_ENCODER = 5
} BhHandleKind;

typedef enum BhGfxKind {
    BH_GFX_TEXTURE = 1,
    BH_GFX_TARGET = 2,
    BH_GFX_ENCODER_TARGET = 3,
    BH_GFX_PREVIEW = 4
} BhGfxKind;

typedef struct BhVideoEncoder BhVideoEncoder;
typedef struct BhPreview BhPreview;
typedef struct BhConverter BhConverter;

typedef struct BhGfxObject {
    BhGfxKind kind;
    ID3D11Texture2D *texture;
    ID3D11ShaderResourceView *shader_view;
    ID3D11RenderTargetView *target_view;
    uint32_t width;
    uint32_t height;
    uint32_t flags;
    uint64_t bytes;
    BhVideoEncoder *encoder;
    BhConverter *converter;
    BhPreview *preview;
} BhGfxObject;

uint64_t bh_handle_add(BhHandleKind kind, void *object);
void *bh_handle_get(uint64_t handle, BhHandleKind kind);
void *bh_handle_take(uint64_t handle, BhHandleKind kind);
void *bh_handle_take_any(BhHandleKind kind, uint64_t *handle_out);
void bh_media_lock_shared(void);
void bh_media_unlock_shared(void);
void bh_media_lock_exclusive(void);
void bh_media_unlock_exclusive(void);

void bh_win_prepare(void);
void bh_win_event(uint32_t kind, uint32_t code, uint64_t subject, uint64_t a);
uint32_t bh_win_fail(const char *context, HRESULT result);
uint32_t bh_win_refuse(const char *message);
uint64_t bh_win_qpc_to_ns(uint64_t counter);
void bh_win_wait_until(uint64_t deadline_ns);
int bh_win_wide(const uint8_t *utf8, size_t len, wchar_t *out, int cap);
void bh_win_utf8(const wchar_t *wide, uint8_t *out, size_t cap);

void bh_gfx_lock(void);
void bh_gfx_unlock(void);
bool bh_gfx_ensure_device(void);
ID3D11Device *bh_gfx_device(void);
ID3D11DeviceContext *bh_gfx_context(void);
IDXGIFactory2 *bh_gfx_factory(void);
uint32_t bh_gfx_vendor(void);
bool bh_gfx_pick_adapter(IDXGIFactory1 *factory, IDXGIAdapter1 **adapter_out);
uint64_t bh_gfx_add_texture(BhGfxKind kind, uint32_t width, uint32_t height, DXGI_FORMAT format, const void *pixels, uint32_t flags);
ID3D11Texture2D *bh_gfx_texture_of(uint64_t handle);
uint64_t bh_gfx_add_encoder_target(BhVideoEncoder *encoder, uint32_t width, uint32_t height);
uint64_t bh_gfx_add_preview(BhPreview *preview);
bool bh_media_foundation_start(void);
void bh_gfx_remove_encoder_target(uint64_t handle);
BhPreview *bh_gfx_preview_of(uint64_t handle);
BhPreview *bh_gfx_take_preview(uint64_t handle);
uint64_t bh_gfx_import_shared(uint64_t shared_handle, uint32_t flags, uint32_t *width_out, uint32_t *height_out);
void bh_gfx_forget_shared(uint64_t shared_handle);
bool bh_gfx_read_texels(uint64_t handle, uint32_t left, uint32_t top, uint32_t width, uint32_t height, uint32_t *texels_out);
void bh_gfx_release_all(void);
void bh_gfx_shutdown(void);

bool bh_preview_begin_locked(BhPreview *preview, ID3D11RenderTargetView **view_out, uint32_t *width_out, uint32_t *height_out);
bool bh_preview_present_locked(BhPreview *preview);
void bh_preview_destroy(BhPreview *preview);

IMFSample *bh_venc_acquire_surface(BhVideoEncoder *encoder, ID3D11Texture2D **texture_out, uint32_t *slice_out);
uint32_t bh_venc_commit_surface(BhVideoEncoder *encoder, IMFSample *sample, uint64_t pts_ns, bool keyframe);
void bh_venc_discard_surface(IMFSample *sample);
void bh_encoders_close_all(void);
uint64_t bh_encoders_backend_mask(void);
uint64_t bh_encoders_codec_mask(void);
void bh_packets_reset(void);

void bh_sources_close_all(void);
void bh_capture_enum_displays(BhDevice *out, size_t cap, uint64_t *count);
void bh_capture_enum_windows(BhDevice *out, size_t cap, uint64_t *count);
void bh_capture_enum_cameras(BhDevice *out, size_t cap, uint64_t *count);

void bh_audio_enum_endpoints(uint32_t audio_kind, BhDevice *out, size_t cap, uint64_t *count);
uint64_t bh_audio_open_passive(uint32_t rate, uint32_t channels);
void bh_audio_feed_passive(uint64_t port, const float *pcm, size_t frames, uint32_t channels, uint64_t pts_ns);
void bh_audio_close_all(void);

uint64_t bh_source_add_web(void *view, uint32_t *slot_out);
void bh_web_view_close(void *view);
void bh_web_tick_all(uint64_t target_ns);
uint64_t bh_web_engines_mask(void);
void bh_web_shutdown(void);

#endif
