#ifndef BLOODY_HOST_H
#define BLOODY_HOST_H

#include <stddef.h>
#include <stdint.h>
#include "bloody_host_types.h"

#define BH_ABI_VERSION 1u

enum {
    BH_ROLE_RENDER = 1,
    BH_ROLE_AUDIO = 2,
    BH_ROLE_MUX = 3
};

enum {
    BH_ENGINE_WEBKIT = 1,
    BH_ENGINE_SERVO = 2,
    BH_ENGINE_CHROME = 3
};

enum {
    BH_SRC_DISPLAY = 1,
    BH_SRC_WINDOW = 2,
    BH_SRC_APP = 3,
    BH_SRC_CAMERA = 4,
    BH_SRC_MEDIA = 5,
    BH_SRC_IMAGE = 6,
    BH_SRC_TEXT = 7,
    BH_SRC_WEB = 8,
    BH_ENUM_APP_ALL = 15
};

enum {
    BH_TARGET_CANVAS = 1,
    BH_TARGET_SCRATCH = 2,
    BH_TARGET_PREVIEW = 3,
    BH_TARGET_ENCODER = 4,
    BH_TARGET_VCAM = 5
};

enum {
    BH_CODEC_H264 = 1,
    BH_CODEC_HEVC = 2,
    BH_CODEC_AV1 = 3,
    BH_CODEC_AAC = 4,
    BH_CODEC_OPUS = 5,
    BH_CODEC_PRORES = 6
};

enum {
    BH_BACKEND_AUTO = 0,
    BH_BACKEND_VIDEOTOOLBOX = 1,
    BH_BACKEND_NVENC = 2,
    BH_BACKEND_AMF = 3,
    BH_BACKEND_QSV = 4,
    BH_BACKEND_MEDIAFOUNDATION = 5,
    BH_BACKEND_SOFTWARE = 6
};

enum {
    BH_AUDIO_CAPTURE = 1,
    BH_AUDIO_LOOPBACK = 2,
    BH_AUDIO_APP_TAP = 3,
    BH_AUDIO_RENDER = 4
};

enum {
    BH_SURFACE_IOSURFACE = 1,
    BH_SURFACE_MACH_PORT = 2,
    BH_SURFACE_DXGI_NT_HANDLE = 3
};

enum {
    BH_EV_SOURCE_STATE = 1,
    BH_EV_DEVICE_CHANGE = 2,
    BH_EV_ENCODER_ERROR = 3,
    BH_EV_GPU_LOST = 4,
    BH_EV_WEB_STATE = 5,
    BH_EV_WEB_AUDIO_PORT = 6,
    BH_EV_PERMISSION = 7,
    BH_EV_XRUN = 8,
    BH_EV_HOTKEY = 9,
    BH_EV_TRAY = 10
};

enum {
    BH_WINDOW_CONTEXT_CLICK = 1,
    BH_WINDOW_TOOL = 2,
    BH_WINDOW_DIALOG = 4
};

enum {
    BH_WINDOW_CHROME_DARK = 1,
    BH_WINDOW_CHROME_CAPTION = 2,
    BH_WINDOW_CHROME_BORDER = 4,
    BH_WINDOW_CHROME_NO_BACKDROP = 8,
    BH_WINDOW_CHROME_OWNER = 16,
    BH_WINDOW_CHROME_ICON = 32
};

enum {
    BH_TRAY_ITEM_SEPARATOR = 1,
    BH_TRAY_ITEM_DISABLED = 2,
    BH_TRAY_ITEM_CHECKED = 4
};

enum {
    BH_TRAY_ACTION_CLICK = 1,
    BH_TRAY_ACTION_MENU_ITEM = 2
};

enum {
    BH_EFFECT_DEFAULT = 0,
    BH_EFFECT_TEXTURE = 1,
    BH_EFFECT_SOLID = 2,
    BH_EFFECT_FX_BASE = 16
};

enum {
    BH_WEB_CMD_RELOAD = 1,
    BH_WEB_CMD_NAVIGATE = 2,
    BH_WEB_CMD_SET_CSS = 3,
    BH_WEB_CMD_EVAL_JS = 4,
    BH_WEB_CMD_SET_MUTED = 5,
    BH_WEB_CMD_SET_SUSPENDED = 6,
    BH_WEB_CMD_PROBE_ALPHA = 7
};

enum {
    BH_WEB_STATE_LOADING = 1,
    BH_WEB_STATE_READY = 2,
    BH_WEB_STATE_FAILED = 3,
    BH_WEB_STATE_CRASHED = 4,
    BH_WEB_STATE_SUSPENDED = 5,
    BH_WEB_STATE_MESSAGE = 6,
    BH_WEB_STATE_ALPHA = 7
};

enum {
    BH_WEB_INPUT_MOVE = 1,
    BH_WEB_INPUT_DOWN = 2,
    BH_WEB_INPUT_UP = 3,
    BH_WEB_INPUT_WHEEL = 4,
    BH_WEB_INPUT_KEY_DOWN = 5,
    BH_WEB_INPUT_KEY_UP = 6,
    BH_WEB_INPUT_CHAR = 7
};

enum {
    BH_PASS_PRESENT = 1,
    BH_PASS_ENCODE = 2,
    BH_PASS_KEYFRAME = 4
};

enum {
    BH_CONVERT_NONE = 0,
    BH_CONVERT_NV12 = 1,
    BH_CONVERT_P010 = 2,
    BH_CONVERT_I420 = 3
};

enum {
    BH_IMAGE_RGBA8 = 0,
    BH_IMAGE_BGRA8 = 1
};

enum {
    BH_PACKET_KEYFRAME = 1,
    BH_PACKET_CONFIG = 2
};

enum {
    BH_VENC_NO_LOW_LATENCY = 1
};

uint32_t bh_abi_version(void);
uint32_t bh_init(const BhInit *init);
void bh_shutdown(void);
uint64_t bh_now_ns(void);
uint32_t bh_caps(BhCaps *out);
uint64_t bh_last_error(uint8_t *msg, size_t cap);
uint32_t bh_sys_stats(const char *disk_path, BhSysStats *out);
uint32_t bh_thread_promote(uint32_t role);
uint64_t bh_events_poll(BhEvent *out, size_t cap);
uint64_t bh_enum(uint32_t kind, BhDevice *out, size_t cap);
uint32_t bh_permission(uint32_t kind, uint32_t request);

uint64_t bh_clock_open(uint32_t num, uint32_t den);
void bh_clock_wait(uint64_t clock_handle, BhTick *out);
uint32_t bh_clock_follow(uint64_t clock_handle, uint64_t source, int64_t guard_ns);
uint32_t bh_clock_demand(uint64_t clock_handle, uint32_t consumers);
void bh_clock_close(uint64_t clock_handle);

uint64_t bh_source_open(const BhSourceDesc *desc, const uint8_t *config, size_t config_len);
uint32_t bh_source_update(uint64_t source, const uint8_t *config, size_t config_len);
uint32_t bh_source_active(uint64_t source, uint32_t active);
uint32_t bh_source_starting(uint64_t source);
uint64_t bh_source_memory_bytes(uint64_t source);
void bh_source_close(uint64_t source);
uint64_t bh_sources_latch(BhSourceFrame *frames, size_t cap);

uint64_t bh_gfx_effect(const BhEffectDesc *desc, const uint8_t *code, size_t code_len);
uint64_t bh_gfx_image(const BhImageDesc *desc, const uint8_t *pixels, size_t len);
uint64_t bh_gfx_target(const BhTargetDesc *desc);
void bh_gfx_release(uint64_t object);
uint64_t bh_gfx_submit(
    const BhFramePlanHead *head,
    const BhTargetPass *passes,
    size_t n_passes,
    const BhDrawItem *items,
    size_t n_items,
    const uint8_t *uniforms,
    size_t n_uniforms
);
uint32_t bh_gfx_stats(BhGfxStats *out);
uint64_t bh_gfx_lost_frames(void);
uint32_t bh_gfx_readback_rgba(uint64_t target_handle, uint8_t *rgba_out, size_t capacity, uint32_t *w_out, uint32_t *h_out);
uint32_t bh_img_encode_png(const uint8_t *rgba, size_t rgba_len, uint32_t width, uint32_t height, uint8_t *out, size_t cap, uint64_t *written_out);

uint64_t bh_preview_open(uint64_t ui_host, const BhRect *rect_px);
uint32_t bh_preview_place(uint64_t preview, const BhRect *rect_px, uint32_t visible);
void bh_preview_close(uint64_t preview);
uint32_t bh_preview_seen(uint64_t preview);
uint32_t bh_preview_shown(uint64_t preview);
uint32_t bh_gfx_take_preview_return(void);

uint64_t bh_audio_open(const BhAudioDesc *desc, const uint8_t *device_uid, size_t uid_len);
uint64_t bh_audio_read(uint64_t port, float *pcm, size_t cap_samples, BhAudioStamp *stamp);
uint64_t bh_audio_write(uint64_t port, const float *pcm, size_t samples, uint64_t pts_ns);
uint32_t bh_audio_wait(uint64_t deadline_ns);
void bh_audio_wake(void);
void bh_audio_close(uint64_t port);

uint64_t bh_venc_open(const BhVideoEncDesc *desc);
uint64_t bh_venc_target(uint64_t encoder);
uint32_t bh_venc_control(uint64_t encoder, uint32_t op, uint64_t value);
uint64_t bh_aenc_open(const BhAudioEncDesc *desc);
uint32_t bh_aenc_push(uint64_t encoder, const float *pcm, size_t samples, uint64_t pts_ns);
void bh_enc_close(uint64_t encoder);
uint64_t bh_packets_read(uint32_t queue, BhPacket *heads, size_t cap_heads, uint8_t *bytes, size_t cap_bytes);
uint32_t bh_packets_wait(uint32_t queue, uint64_t deadline_ns);
uint32_t bh_packets_wait_any(uint32_t queue_mask, uint64_t deadline_ns);
void bh_packets_wake(void);

uint32_t bh_web_engine_load(uint32_t engine, const uint8_t *library_path, size_t len);
uint64_t bh_web_open(const BhWebDesc *desc, const uint8_t *url, size_t url_len);
uint32_t bh_web_command(uint64_t source, uint32_t op, const uint8_t *arg, size_t len);
uint32_t bh_web_input(uint64_t source, const BhInput *event);

uint64_t bh_vcam_open(const BhTargetDesc *desc);
void bh_vcam_close(uint64_t vcam);

uint64_t bh_hotkey_register(uint32_t keycode, uint32_t modifiers);
uint32_t bh_hotkey_unregister(uint64_t handle);

uint64_t bh_fx_open_plugin(const uint8_t *path, size_t len, uint32_t rate, uint32_t channels);
uint32_t bh_fx_set_param(uint64_t handle, uint32_t parameter, float value);
uint32_t bh_fx_process(uint64_t handle, float *pcm, size_t frames);
uint64_t bh_fx_save_state(uint64_t handle, uint8_t *out, size_t cap);
uint32_t bh_fx_restore_state(uint64_t handle, const uint8_t *state, size_t len);
void bh_fx_close(uint64_t handle);

uint32_t bh_window_adopt(uint64_t ui_host, uint32_t flags);
uint32_t bh_window_release(uint64_t ui_host);
uint32_t bh_window_chrome(uint64_t ui_host, const BhWindowChrome *chrome);
uint32_t bh_window_frame(uint64_t ui_host, BhRect *out_screen_rect);
uint32_t bh_window_raise(uint64_t ui_host);

uint32_t bh_tray_open(const uint8_t *tooltip_utf8, size_t tooltip_len);
uint32_t bh_tray_update(const BhTrayItem *items, size_t count);
void bh_tray_close(void);

typedef struct BhWebHost {
    uint32_t abi;
    uint32_t reserved;
    void *ctx;
    void (*frame)(void *ctx, uint64_t view, const BhSurface *surface, uint64_t pts_ns);
    void (*audio)(void *ctx, uint64_t view, const float *pcm, size_t frames, uint32_t channels, uint32_t rate, uint64_t pts_ns);
    void (*event)(void *ctx, uint64_t view, uint32_t kind, uint32_t code, const uint8_t *text, size_t len);
    uint64_t (*now_ns)(void);
} BhWebHost;

typedef struct BhWebEngine {
    uint32_t abi;
    uint32_t engine;
    uint64_t (*open)(const BhWebDesc *desc, const uint8_t *url, size_t url_len);
    uint32_t (*command)(uint64_t view, uint32_t op, const uint8_t *arg, size_t len);
    uint32_t (*input)(uint64_t view, const BhInput *event);
    uint32_t (*tick)(uint64_t view, uint64_t target_ns);
    void (*close)(uint64_t view);
    void (*shutdown)(void);
} BhWebEngine;

uint32_t bh_web_engine_entry(const BhWebHost *host, BhWebEngine *out);

#endif
