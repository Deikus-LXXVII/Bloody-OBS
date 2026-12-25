#ifndef BLOODY_HOST_MAC_INTERNAL_H
#define BLOODY_HOST_MAC_INTERNAL_H

#import <AppKit/AppKit.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <IOSurface/IOSurface.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <pthread.h>
#include <stdatomic.h>
#include "bloody_host.h"
#include "rings.h"

#define BH_MAC_MAX_PACKET_QUEUES 8u
#define BH_MAC_NS_PER_SECOND 1000000000ull
#define BH_MAC_FRAME_PREMULTIPLIED 1u
#define BH_MAC_FRAME_FLIP_Y 2u
#define BH_MAC_CODEC_PRORES BH_CODEC_PRORES
#define BH_MAC_EV_HOTKEY BH_EV_HOTKEY

enum {
    BH_MAC_PACKET_KEYFRAME = 1,
    BH_MAC_PACKET_CONFIG = 2
};

enum {
    BH_MAC_VENC_FORCE_KEYFRAME = 1,
    BH_MAC_VENC_BITRATE_KBPS = 2,
    BH_MAC_VENC_FLUSH = 3
};

enum {
    BH_MAC_PERMISSION_SCREEN = 1,
    BH_MAC_PERMISSION_MICROPHONE = 2,
    BH_MAC_PERMISSION_CAMERA = 3
};

enum {
    BH_MAC_ENUM_AUDIO_INPUT = 0x100 + BH_AUDIO_CAPTURE,
    BH_MAC_ENUM_AUDIO_OUTPUT = 0x100 + BH_AUDIO_RENDER
};

enum {
    BH_MAC_RACE_TOGGLE_SOURCE = 1,
    BH_MAC_RACE_CLOSE = 2,
    BH_MAC_RACE_DEMAND_CLOCK = 3,
    BH_MAC_RACE_WAIT_CLOCK = 4
};

@interface BhMacFrame : NSObject {
@public
    CVPixelBufferRef pixelBuffer;
    uint64_t ptsNs;
    uint64_t sequence;
    uint32_t flags;
}
@end

@interface BhMacTexture : NSObject {
@public
    id<MTLTexture> primary;
    id<MTLTexture> chroma;
    uint32_t width;
    uint32_t height;
    BOOL premultiplied;
    BOOL flippedVertically;
    uint64_t ownedBytes;
    BhMacFrame *backingFrame;
}
@end

@interface BhMacSource : NSObject {
@public
    uint64_t handle;
    uint32_t slot;
    uint32_t kind;
    BhMacFrame *latched;
    BhMacTexture *currentTexture;
    NSMutableDictionary<NSNumber *, NSNumber *> *textureHandles;
    void (^closeHandler)(void);
    void (^activeHandler)(BOOL active);
    BOOL (^updateHandler)(NSDictionary<NSString *, NSString *> *settings);
    BOOL closed;
}
- (void)publishPixelBuffer:(CVPixelBufferRef)buffer ptsNs:(uint64_t)ptsNs flags:(uint32_t)flags;
@end

@interface BhMacPlanes : NSObject {
@public
    id<MTLTexture> luma;
    id<MTLTexture> chroma;
}
@end

@interface BhMacVideoEncoder : NSObject {
@public
    uint64_t handle;
    uint32_t width;
    uint32_t height;
    BOOL fullRange;
    BhMacTexture *composite;
    NSMutableDictionary<NSNumber *, BhMacPlanes *> *planesBySurface;
    dispatch_group_t gpuWork;
    dispatch_queue_t encodeQueue;
}
- (CVPixelBufferRef)beginGpuEncode CF_RETURNS_RETAINED;
- (void)encodePixelBuffer:(CVPixelBufferRef)buffer ptsNs:(uint64_t)ptsNs keyframe:(BOOL)keyframe;
- (void)close;
@end

@interface BhMacPreview : NSObject {
@public
    CAMetalLayer *layer;
    NSView *view;
    NSWindow *window;
    _Atomic uint32_t visible;
    _Atomic uint32_t acquiredDrawables;
    _Atomic uint32_t presentedDrawables;
}
@end

@interface BhMacVirtualCam : NSObject {
@public
    uint64_t handle;
    uint32_t width;
    uint32_t height;
}
- (id<MTLTexture>)acquireBackTexture:(uint32_t *)index ticket:(uint64_t *)ticket;
- (void)finishBuffer:(uint32_t)index ticket:(uint64_t)ticket ptsNs:(uint64_t)ptsNs completed:(BOOL)completed;
- (void)close;
@end

uint64_t bh_mac_register(id object);
id bh_mac_lookup(uint64_t handle, Class expected);
id bh_mac_claim(uint64_t handle, Class expected);
id bh_mac_unregister(uint64_t handle);
NSArray *bh_mac_objects(Class expected);

void bh_mac_push_event(uint32_t kind, uint32_t code, uint64_t subject, uint64_t a, uint64_t b);
void bh_mac_texture_set_frame(BhMacTexture *texture, BhMacFrame *frame);
BhMacFrame *bh_mac_texture_retain_frame(BhMacTexture *texture);
bool bh_mac_wait_semaphore(dispatch_semaphore_t semaphore, double seconds);
void bh_mac_sleep_until(uint64_t deadline_ns);
void bh_mac_on_main(dispatch_block_t block);
void bh_mac_activity_retain(void);
void bh_mac_activity_release(void);
uint64_t bh_mac_host_time_to_ns(uint64_t host_time);
void bh_mac_copy_text(uint8_t *destination, size_t capacity, NSString *text);

BhMacSource *bh_mac_source_create(uint32_t kind);
BhMacSource *bh_mac_source_find(uint64_t handle);
bool bh_mac_source_install(
    BhMacSource *source,
    void (^activate)(BOOL active),
    dispatch_block_t close,
    BOOL (^update)(NSDictionary<NSString *, NSString *> *settings)
);
void bh_mac_source_close_all(void);

bool bh_mac_gfx_start(void);
id<MTLDevice> bh_mac_device(void);
BhMacTexture *bh_mac_texture_from_surface(IOSurfaceRef surface);
void bh_mac_count_readback(uint64_t bytes);
void bh_mac_gfx_release_scratch(void);
uint32_t bh_mac_probe_texel(uint64_t object, uint32_t x, uint32_t y);
uint64_t bh_mac_probe_preview(uint64_t preview);
void bh_mac_probe_race(uint32_t action, uint64_t object, uint32_t rounds, uint64_t delay_ns);
uint64_t bh_mac_probe_race_pending(void);
uint64_t bh_mac_probe_race_stamp(void);
uint32_t bh_mac_probe_hotkey_identifier(uint64_t handle);
uint32_t bh_mac_probe_hotkey_post(uint32_t identifier, uint32_t pressed);
uint32_t bh_mac_probe_hotkey_deliver(uint32_t identifier, uint32_t pressed);
int32_t bh_mac_probe_fx_supply(uint64_t handle, uint32_t buffers, uint32_t frames, uint32_t capacity, float *out,
                               size_t length);

typedef void (^BhMacPcmSink)(const float *pcm, size_t frames, uint64_t pts_ns);
typedef void (^BhMacStop)(void);

uint64_t bh_mac_enum_windows(BhDevice *out, size_t cap);
uint64_t bh_mac_enum_apps(BhDevice *out, size_t cap);
uint64_t bh_mac_enum_cameras(BhDevice *out, size_t cap);
uint64_t bh_mac_enum_audio(uint32_t kind, BhDevice *out, size_t cap);
bool bh_mac_capture_attach(BhMacSource *source, const BhSourceDesc *desc, NSString *identifier);
bool bh_mac_camera_attach(BhMacSource *source, const BhSourceDesc *desc, NSString *identifier);
BhMacStop bh_mac_capture_audio(uint64_t port, pid_t application, uint32_t rate, uint32_t channels, BhMacPcmSink sink);
uint64_t bh_mac_encoders_codec_mask(void);
void bh_mac_encoders_close_all(void);
void bh_mac_audio_close_all(void);
uint64_t bh_mac_audio_open_passive(uint32_t rate, uint32_t channels);
void bh_mac_audio_feed_passive(uint64_t port, const float *pcm, size_t frames, uint32_t channels, uint64_t pts_ns);
uint64_t bh_mac_web_engines_mask(void);
void bh_mac_web_close_all(void);
void bh_mac_preview_close_all(void);

NSDictionary<NSString *, NSString *> *bh_mac_parse_settings(const uint8_t *config, size_t length);
bool bh_mac_holds_nul(NSString *text);
double bh_mac_setting_number(NSDictionary<NSString *, NSString *> *settings, NSString *key, double fallback);
bool bh_mac_setting_flag(NSDictionary<NSString *, NSString *> *settings, NSString *key, bool fallback);
NSString *bh_mac_setting_path(NSDictionary<NSString *, NSString *> *settings, NSString *key);
CVPixelBufferRef bh_mac_new_bgra_buffer(size_t width, size_t height) CF_RETURNS_RETAINED;

bool bh_mac_media_attach(BhMacSource *source, NSDictionary<NSString *, NSString *> *settings);
bool bh_mac_text_attach(BhMacSource *source, const BhSourceDesc *desc, NSDictionary<NSString *, NSString *> *settings);
bool bh_mac_image_attach(BhMacSource *source, NSDictionary<NSString *, NSString *> *settings);
void bh_mac_vcam_close_all(void);
void bh_mac_fx_close_all(void);
void bh_mac_hotkey_close_all(void);
void bh_mac_hotkey_pump(void);

#endif
