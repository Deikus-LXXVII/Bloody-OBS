#ifndef BLOODY_HOST_WIN_INTERNAL_H
#define BLOODY_HOST_WIN_INTERNAL_H

#include <windows.h>
#include <d3d11_4.h>
#include <dxgi1_6.h>
#include <mfapi.h>
#include <mfidl.h>
#include <mftransform.h>
#include <stdatomic.h>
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
#define BH_SOURCE_FLAG_CURSOR 1u
#define BH_SOURCE_STATE_ACTIVE 1u
#define BH_SOURCE_STATE_UNAVAILABLE 2u
#define BH_TEXTURE_PREMULTIPLIED 1u
#define BH_TEXTURE_OPAQUE 2u
#define BH_TEXTURE_FLIP_Y 4u
#define BH_DECODE_HARDWARE 1u
#define BH_PASS_PROBE_TEXEL 0x80000000u
#define BH_EV_TEXEL_PROBE 0x100u
#define BH_IMAGE_FORMAT_RGBA8 0u
#define BH_IMAGE_FORMAT_BGRA8 1u
#define BH_WIN_EV_HOTKEY 9u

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
    BH_GFX_PREVIEW = 4,
    BH_GFX_VCAM = 5
} BhGfxKind;

typedef struct BhVideoEncoder BhVideoEncoder;
typedef struct BhPreview BhPreview;
typedef struct BhConverter BhConverter;
typedef struct BhVcam BhVcam;

typedef struct BhGfxObject {
    BhGfxKind kind;
    ID3D11Texture2D *texture;
    ID3D11ShaderResourceView *shader_view;
    ID3D11RenderTargetView *target_view;
    ID3D11VideoProcessorEnumerator *video_enumerator;
    ID3D11VideoProcessorInputView *video_input;
    uint32_t width;
    uint32_t height;
    uint32_t flags;
    bool opaque;
    uint64_t bytes;
    BhVideoEncoder *encoder;
    BhConverter *converter;
    BhPreview *preview;
    BhVcam *vcam;
} BhGfxObject;

typedef struct BhWorker {
    HANDLE thread;
    HANDLE stop;
    HANDLE wake;
    HANDLE timer;
    ULONGLONG close_deadline_ms;
    _Atomic long owners;
    void (*run)(void *owner);
    void (*dispose)(void *owner);
    void *owner;
} BhWorker;

typedef struct BhPublisher {
    SRWLOCK lock;
    bool retired;
    uint32_t slot;
    uint64_t handle;
    uint64_t texture;
    uint32_t width;
    uint32_t height;
    uint32_t flags;
    uint64_t sequence;
    uint32_t reported_state;
} BhPublisher;

typedef struct BhSourceProvider {
    void *(*open)(const BhSourceDesc *desc, const uint8_t *config, size_t config_len, uint32_t slot, uint64_t handle);
    void (*destroy)(void *impl);
    uint32_t (*update)(void *impl, const uint8_t *config, size_t config_len);
    void (*set_active)(void *impl, bool active);
    void (*poll)(void *impl);
    void (*stop)(void *impl);
} BhSourceProvider;

#define BH_CONFIG_ENTRIES 32u

typedef struct BhConfig {
    char *storage;
    uint32_t count;
    const char *keys[BH_CONFIG_ENTRIES];
    const char *values[BH_CONFIG_ENTRIES];
} BhConfig;

typedef struct BhSizeInt32 {
    INT32 width;
    INT32 height;
} BhSizeInt32;

typedef struct BhWgc {
    void *item;
    void *device;
    void *pool;
    void *session;
    BhSizeInt32 size;
} BhWgc;

typedef struct BhWgcRetry {
    uint64_t at_ns;
    uint64_t backoff_ns;
} BhWgcRetry;

typedef struct BhWindowSurface {
    HDC context;
    HBITMAP bitmap;
    HGDIOBJ original;
    uint32_t *pixels;
    uint32_t *previous;
    uint32_t width;
    uint32_t height;
    bool published;
} BhWindowSurface;

typedef struct BhWindowGrab {
    HWND window;
    bool show_cursor;
    BhWgc capture;
    BhWgcRetry retry;
    BhWindowSurface surface;
} BhWindowGrab;

uint64_t bh_handle_add(BhHandleKind kind, void *object);
void *bh_handle_get(uint64_t handle, BhHandleKind kind);
void *bh_handle_acquire(uint64_t handle, BhHandleKind kind, void (*retain)(void *object));
void *bh_handle_take(uint64_t handle, BhHandleKind kind);
void *bh_handle_take_any(BhHandleKind kind, uint64_t *handle_out);
void bh_media_lock_shared(void);
void bh_media_unlock_shared(void);
void bh_media_lock_exclusive(void);
void bh_media_unlock_exclusive(void);

void bh_win_prepare(void);
void bh_win_event(uint32_t kind, uint32_t code, uint64_t subject, uint64_t a);
void bh_win_event_detail(uint32_t kind, uint32_t code, uint64_t subject, uint64_t a, uint64_t b);
uint32_t bh_win_fail(const char *context, HRESULT result);
uint32_t bh_win_refuse(const char *message);
uint64_t bh_win_qpc_to_ns(uint64_t counter);
void bh_win_wait_until(uint64_t deadline_ns);
void bh_win_wait_event_until(HANDLE event, uint64_t deadline_ns);
int bh_win_wide(const uint8_t *utf8, size_t len, wchar_t *out, int cap);
void bh_win_utf8(const wchar_t *wide, uint8_t *out, size_t cap);

void bh_gfx_lock(void);
void bh_gfx_unlock(void);
bool bh_gfx_ensure_device(void);
bool bh_gfx_multithread_protected(void);
ID3D11Device *bh_gfx_retain_device(void);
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
uint64_t bh_gfx_add_vcam(BhVcam *vcam, uint32_t width, uint32_t height);
BhVcam *bh_gfx_take_vcam(uint64_t handle);
uint64_t bh_gfx_take_any_vcam(BhVcam **vcam_out);
void bh_gfx_count_readback(uint64_t bytes);
ID3D11VideoDevice *bh_gfx_video_device(void);
ID3D11VideoContext *bh_gfx_video_context(void);
BhPreview *bh_gfx_preview_of(uint64_t handle);
BhPreview *bh_gfx_take_preview(uint64_t handle);
uint64_t bh_gfx_import_shared(uint64_t shared_handle, uint32_t flags, uint32_t *width_out, uint32_t *height_out);
void bh_gfx_forget_shared(uint64_t shared_handle);
bool bh_gfx_read_texels(uint64_t handle, uint32_t left, uint32_t top, uint32_t width, uint32_t height, uint32_t *texels_out);
void bh_gfx_trim(void);
void bh_gfx_release_all(void);
void bh_gfx_shutdown(void);

bool bh_preview_begin_locked(BhPreview *preview, ID3D11RenderTargetView **view_out, uint32_t *width_out, uint32_t *height_out);
bool bh_preview_present_locked(BhPreview *preview);
void bh_preview_destroy(BhPreview *preview);

IMFSample *bh_venc_acquire_surface(BhVideoEncoder *encoder, ID3D11Texture2D **texture_out, uint32_t *slice_out);
uint32_t bh_venc_commit_surface(BhVideoEncoder *encoder, IMFSample *sample, uint64_t pts_ns, bool keyframe);
void bh_venc_discard_surface(IMFSample *sample);
void bh_encoders_close_all(void);
bool bh_encoders_open(void);
void bh_encoders_caps(uint64_t *backends_out, uint64_t *codecs_out);
void bh_encoders_forget_caps(void);
void bh_packets_reset(void);

void bh_sources_close_all(void);
uint64_t bh_source_add_web(void *view, uint32_t *slot_out);
void bh_capture_enum_displays(BhDevice *out, size_t cap, uint64_t *count);
void bh_capture_enum_windows(BhDevice *out, size_t cap, uint64_t *count);
void bh_capture_enum_cameras(BhDevice *out, size_t cap, uint64_t *count);
void bh_capture_enum_apps(BhDevice *out, size_t cap, uint64_t *count);

extern const BhSourceProvider bh_display_provider;
extern const BhSourceProvider bh_window_provider;
extern const BhSourceProvider bh_camera_provider;
extern const BhSourceProvider bh_app_provider;
extern const BhSourceProvider bh_media_provider;
extern const BhSourceProvider bh_image_provider;
extern const BhSourceProvider bh_text_provider;

void bh_publisher_init(BhPublisher *publisher, uint32_t slot, uint64_t handle, uint32_t flags);
ID3D11Texture2D *bh_publisher_begin(BhPublisher *publisher, uint32_t width, uint32_t height);
void bh_publisher_end(BhPublisher *publisher, bool publish, uint64_t pts_ns, uint32_t rotation);
bool bh_publisher_pixels(BhPublisher *publisher, const uint8_t *pixels, uint32_t row_bytes, uint32_t width, uint32_t height);
void bh_publisher_report(BhPublisher *publisher, uint32_t state, HRESULT result, uint64_t detail);
void bh_publisher_blank(BhPublisher *publisher);
void bh_publisher_retire(BhPublisher *publisher);

bool bh_worker_init(BhWorker *worker, void *owner, void (*run)(void *), void (*dispose)(void *));
bool bh_worker_start(BhWorker *worker);
bool bh_worker_wait(BhWorker *worker, uint64_t timeout_ns);
bool bh_worker_stopping(const BhWorker *worker);
void bh_worker_wake(BhWorker *worker);
void bh_worker_stop(BhWorker *worker);
void bh_worker_close(BhWorker *worker);
uint32_t bh_workers_active(void);

bool bh_config_parse(const uint8_t *bytes, size_t len, BhConfig *config);
void bh_config_free(BhConfig *config);
const char *bh_config_text(const BhConfig *config, const char *key);
bool bh_config_number(const BhConfig *config, const char *key, double *value_out);
bool bh_config_flag(const BhConfig *config, const char *key, bool *value_out);
bool bh_config_color(const BhConfig *config, const char *key, uint32_t *rgba_out);
bool bh_config_path(const BhConfig *config, const char *key, wchar_t *path_out, int cap);

HRESULT bh_winrt_factory(const wchar_t *name, const GUID *iid, void **factory);
HRESULT bh_wgc_item_for_window(HWND window, void **item);
HRESULT bh_wgc_item_for_monitor(HMONITOR monitor, void **item);
HRESULT bh_wgc_start(BhWgc *capture, ID3D11Device *device, bool show_cursor);
bool bh_wgc_resized(const BhWgc *capture, BhSizeInt32 content);
bool bh_wgc_unsupported(HRESULT result);
bool bh_wgc_retry_due(const BhWgcRetry *retry);
bool bh_wgc_settle(BhWgc *capture, BhWgcRetry *retry, HRESULT result);
void *bh_wgc_latest_frame(BhWgc *capture);
HRESULT bh_wgc_frame_texture(void *frame, ID3D11Texture2D **texture_out, BhSizeInt32 *content_out);
void bh_wgc_close_frame(void **frame);
void bh_wgc_stop(BhWgc *capture);

void bh_window_grab_init(BhWindowGrab *grab, HWND window, bool show_cursor);
void bh_window_grab_poll(BhWindowGrab *grab, BhPublisher *publisher);
void bh_window_grab_stop(BhWindowGrab *grab);
void bh_window_grab_destroy(BhWindowGrab *grab);
bool bh_dwm_cloaked(HWND window);
void bh_process_executable(DWORD process, uint8_t *out, size_t cap);

void bh_vcam_frame_locked(BhVcam *vcam, ID3D11Texture2D *source, uint64_t pts_ns);
void bh_vcam_close_all(void);

void bh_audio_enum_endpoints(uint32_t audio_kind, BhDevice *out, size_t cap, uint64_t *count);
uint64_t bh_audio_open_passive(uint32_t rate, uint32_t channels);
void bh_audio_feed_passive(uint64_t port, const float *pcm, size_t frames, uint32_t channels, uint64_t pts_ns);
void bh_audio_close_all(void);

void bh_clocks_close_all(void);

void bh_win_hotkey_close_all(void);

void bh_win_chrome_close_all(void);

void bh_win_fx_close_all(void);

uint32_t bh_win_av1_has_sequence_header(const uint8_t *data, size_t size);

void bh_web_view_close(void *view);
void bh_web_tick_all(uint64_t target_ns);
uint64_t bh_web_engines_mask(void);
void bh_web_shutdown(void);

#endif
