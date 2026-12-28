#ifndef BLOODY_HOST_TYPES_H
#define BLOODY_HOST_TYPES_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct BhTick {
    uint64_t index;
    uint64_t target_ns;
    uint64_t woke_ns;
    uint32_t missed;
    uint32_t flags;
} BhTick;
_Static_assert(sizeof(BhTick) == 32, "BhTick: size");
_Static_assert(_Alignof(BhTick) == 8, "BhTick: align");
_Static_assert(offsetof(BhTick, index) == 0, "BhTick.index: offset");
_Static_assert(offsetof(BhTick, target_ns) == 8, "BhTick.target_ns: offset");
_Static_assert(offsetof(BhTick, woke_ns) == 16, "BhTick.woke_ns: offset");
_Static_assert(offsetof(BhTick, missed) == 24, "BhTick.missed: offset");
_Static_assert(offsetof(BhTick, flags) == 28, "BhTick.flags: offset");

typedef struct BhSourceFrame {
    uint64_t source;
    uint64_t texture;
    uint64_t pts_ns;
    uint64_t seq;
    uint32_t width;
    uint32_t height;
    uint32_t format;
    uint32_t color;
    uint32_t flags;
    uint32_t rotation;
} BhSourceFrame;
_Static_assert(sizeof(BhSourceFrame) == 56, "BhSourceFrame: size");
_Static_assert(_Alignof(BhSourceFrame) == 8, "BhSourceFrame: align");
_Static_assert(offsetof(BhSourceFrame, source) == 0, "BhSourceFrame.source: offset");
_Static_assert(offsetof(BhSourceFrame, texture) == 8, "BhSourceFrame.texture: offset");
_Static_assert(offsetof(BhSourceFrame, pts_ns) == 16, "BhSourceFrame.pts_ns: offset");
_Static_assert(offsetof(BhSourceFrame, seq) == 24, "BhSourceFrame.seq: offset");
_Static_assert(offsetof(BhSourceFrame, width) == 32, "BhSourceFrame.width: offset");
_Static_assert(offsetof(BhSourceFrame, height) == 36, "BhSourceFrame.height: offset");
_Static_assert(offsetof(BhSourceFrame, format) == 40, "BhSourceFrame.format: offset");
_Static_assert(offsetof(BhSourceFrame, color) == 44, "BhSourceFrame.color: offset");
_Static_assert(offsetof(BhSourceFrame, flags) == 48, "BhSourceFrame.flags: offset");
_Static_assert(offsetof(BhSourceFrame, rotation) == 52, "BhSourceFrame.rotation: offset");

typedef struct BhDrawItem {
    uint64_t texture;
    uint64_t aux_texture;
    uint32_t effect;
    uint32_t uniform_off;
    uint32_t uniform_len;
    uint32_t blend;
    uint32_t sampler;
    uint32_t flags;
    float opacity;
    uint32_t reserved;
    float xform[6];
    float uv[4];
    uint32_t scissor[4];
} BhDrawItem;
_Static_assert(sizeof(BhDrawItem) == 104, "BhDrawItem: size");
_Static_assert(_Alignof(BhDrawItem) == 8, "BhDrawItem: align");
_Static_assert(offsetof(BhDrawItem, texture) == 0, "BhDrawItem.texture: offset");
_Static_assert(offsetof(BhDrawItem, aux_texture) == 8, "BhDrawItem.aux_texture: offset");
_Static_assert(offsetof(BhDrawItem, effect) == 16, "BhDrawItem.effect: offset");
_Static_assert(offsetof(BhDrawItem, uniform_off) == 20, "BhDrawItem.uniform_off: offset");
_Static_assert(offsetof(BhDrawItem, uniform_len) == 24, "BhDrawItem.uniform_len: offset");
_Static_assert(offsetof(BhDrawItem, blend) == 28, "BhDrawItem.blend: offset");
_Static_assert(offsetof(BhDrawItem, sampler) == 32, "BhDrawItem.sampler: offset");
_Static_assert(offsetof(BhDrawItem, flags) == 36, "BhDrawItem.flags: offset");
_Static_assert(offsetof(BhDrawItem, opacity) == 40, "BhDrawItem.opacity: offset");
_Static_assert(offsetof(BhDrawItem, reserved) == 44, "BhDrawItem.reserved: offset");
_Static_assert(offsetof(BhDrawItem, xform) == 48, "BhDrawItem.xform: offset");
_Static_assert(offsetof(BhDrawItem, uv) == 72, "BhDrawItem.uv: offset");
_Static_assert(offsetof(BhDrawItem, scissor) == 88, "BhDrawItem.scissor: offset");

typedef struct BhTargetPass {
    uint64_t target;
    uint64_t pts_ns;
    uint32_t first_item;
    uint32_t item_count;
    uint32_t load;
    uint32_t convert;
    uint32_t flags;
    uint32_t reserved;
    float clear[4];
} BhTargetPass;
_Static_assert(sizeof(BhTargetPass) == 56, "BhTargetPass: size");
_Static_assert(_Alignof(BhTargetPass) == 8, "BhTargetPass: align");
_Static_assert(offsetof(BhTargetPass, target) == 0, "BhTargetPass.target: offset");
_Static_assert(offsetof(BhTargetPass, pts_ns) == 8, "BhTargetPass.pts_ns: offset");
_Static_assert(offsetof(BhTargetPass, first_item) == 16, "BhTargetPass.first_item: offset");
_Static_assert(offsetof(BhTargetPass, item_count) == 20, "BhTargetPass.item_count: offset");
_Static_assert(offsetof(BhTargetPass, load) == 24, "BhTargetPass.load: offset");
_Static_assert(offsetof(BhTargetPass, convert) == 28, "BhTargetPass.convert: offset");
_Static_assert(offsetof(BhTargetPass, flags) == 32, "BhTargetPass.flags: offset");
_Static_assert(offsetof(BhTargetPass, reserved) == 36, "BhTargetPass.reserved: offset");
_Static_assert(offsetof(BhTargetPass, clear) == 40, "BhTargetPass.clear: offset");

typedef struct BhFramePlanHead {
    uint32_t abi;
    uint32_t pass_count;
    uint32_t item_count;
    uint32_t uniform_bytes;
    uint64_t tick_index;
    uint64_t deadline_ns;
} BhFramePlanHead;
_Static_assert(sizeof(BhFramePlanHead) == 32, "BhFramePlanHead: size");
_Static_assert(_Alignof(BhFramePlanHead) == 8, "BhFramePlanHead: align");
_Static_assert(offsetof(BhFramePlanHead, abi) == 0, "BhFramePlanHead.abi: offset");
_Static_assert(offsetof(BhFramePlanHead, pass_count) == 4, "BhFramePlanHead.pass_count: offset");
_Static_assert(offsetof(BhFramePlanHead, item_count) == 8, "BhFramePlanHead.item_count: offset");
_Static_assert(offsetof(BhFramePlanHead, uniform_bytes) == 12, "BhFramePlanHead.uniform_bytes: offset");
_Static_assert(offsetof(BhFramePlanHead, tick_index) == 16, "BhFramePlanHead.tick_index: offset");
_Static_assert(offsetof(BhFramePlanHead, deadline_ns) == 24, "BhFramePlanHead.deadline_ns: offset");

typedef struct BhEvent {
    uint32_t kind;
    uint32_t code;
    uint64_t subject;
    uint64_t a;
    uint64_t b;
    uint64_t t_ns;
} BhEvent;
_Static_assert(sizeof(BhEvent) == 40, "BhEvent: size");
_Static_assert(_Alignof(BhEvent) == 8, "BhEvent: align");
_Static_assert(offsetof(BhEvent, kind) == 0, "BhEvent.kind: offset");
_Static_assert(offsetof(BhEvent, code) == 4, "BhEvent.code: offset");
_Static_assert(offsetof(BhEvent, subject) == 8, "BhEvent.subject: offset");
_Static_assert(offsetof(BhEvent, a) == 16, "BhEvent.a: offset");
_Static_assert(offsetof(BhEvent, b) == 24, "BhEvent.b: offset");
_Static_assert(offsetof(BhEvent, t_ns) == 32, "BhEvent.t_ns: offset");

typedef struct BhPacket {
    uint64_t encoder;
    int64_t pts_ns;
    int64_t dts_ns;
    uint32_t offset;
    uint32_t size;
    uint32_t flags;
    uint32_t track;
} BhPacket;
_Static_assert(sizeof(BhPacket) == 40, "BhPacket: size");
_Static_assert(_Alignof(BhPacket) == 8, "BhPacket: align");
_Static_assert(offsetof(BhPacket, encoder) == 0, "BhPacket.encoder: offset");
_Static_assert(offsetof(BhPacket, pts_ns) == 8, "BhPacket.pts_ns: offset");
_Static_assert(offsetof(BhPacket, dts_ns) == 16, "BhPacket.dts_ns: offset");
_Static_assert(offsetof(BhPacket, offset) == 24, "BhPacket.offset: offset");
_Static_assert(offsetof(BhPacket, size) == 28, "BhPacket.size: offset");
_Static_assert(offsetof(BhPacket, flags) == 32, "BhPacket.flags: offset");
_Static_assert(offsetof(BhPacket, track) == 36, "BhPacket.track: offset");

typedef struct BhInit {
    uint32_t abi;
    uint32_t flags;
    uint64_t ui_host;
} BhInit;
_Static_assert(sizeof(BhInit) == 16, "BhInit: size");
_Static_assert(_Alignof(BhInit) == 8, "BhInit: align");
_Static_assert(offsetof(BhInit, abi) == 0, "BhInit.abi: offset");
_Static_assert(offsetof(BhInit, flags) == 4, "BhInit.flags: offset");
_Static_assert(offsetof(BhInit, ui_host) == 8, "BhInit.ui_host: offset");

typedef struct BhCaps {
    uint32_t os;
    uint32_t gfx_api;
    uint64_t encoders;
    uint64_t engines;
    uint64_t features;
    uint32_t max_texture;
    uint32_t reserved;
} BhCaps;
_Static_assert(sizeof(BhCaps) == 40, "BhCaps: size");
_Static_assert(_Alignof(BhCaps) == 8, "BhCaps: align");
_Static_assert(offsetof(BhCaps, os) == 0, "BhCaps.os: offset");
_Static_assert(offsetof(BhCaps, gfx_api) == 4, "BhCaps.gfx_api: offset");
_Static_assert(offsetof(BhCaps, encoders) == 8, "BhCaps.encoders: offset");
_Static_assert(offsetof(BhCaps, engines) == 16, "BhCaps.engines: offset");
_Static_assert(offsetof(BhCaps, features) == 24, "BhCaps.features: offset");
_Static_assert(offsetof(BhCaps, max_texture) == 32, "BhCaps.max_texture: offset");
_Static_assert(offsetof(BhCaps, reserved) == 36, "BhCaps.reserved: offset");

typedef struct BhRect {
    int32_t x;
    int32_t y;
    uint32_t w;
    uint32_t h;
} BhRect;
_Static_assert(sizeof(BhRect) == 16, "BhRect: size");
_Static_assert(_Alignof(BhRect) == 4, "BhRect: align");
_Static_assert(offsetof(BhRect, x) == 0, "BhRect.x: offset");
_Static_assert(offsetof(BhRect, y) == 4, "BhRect.y: offset");
_Static_assert(offsetof(BhRect, w) == 8, "BhRect.w: offset");
_Static_assert(offsetof(BhRect, h) == 12, "BhRect.h: offset");

typedef struct BhDevice {
    uint64_t id;
    uint32_t kind;
    uint32_t flags;
    uint32_t w;
    uint32_t h;
    uint8_t name[112];
    uint8_t uid[128];
} BhDevice;
_Static_assert(sizeof(BhDevice) == 264, "BhDevice: size");
_Static_assert(_Alignof(BhDevice) == 8, "BhDevice: align");
_Static_assert(offsetof(BhDevice, id) == 0, "BhDevice.id: offset");
_Static_assert(offsetof(BhDevice, kind) == 8, "BhDevice.kind: offset");
_Static_assert(offsetof(BhDevice, flags) == 12, "BhDevice.flags: offset");
_Static_assert(offsetof(BhDevice, w) == 16, "BhDevice.w: offset");
_Static_assert(offsetof(BhDevice, h) == 20, "BhDevice.h: offset");
_Static_assert(offsetof(BhDevice, name) == 24, "BhDevice.name: offset");
_Static_assert(offsetof(BhDevice, uid) == 136, "BhDevice.uid: offset");

typedef struct BhSourceDesc {
    uint32_t kind;
    uint32_t flags;
    uint32_t w;
    uint32_t h;
    uint32_t fps_num;
    uint32_t fps_den;
    uint64_t device;
} BhSourceDesc;
_Static_assert(sizeof(BhSourceDesc) == 32, "BhSourceDesc: size");
_Static_assert(_Alignof(BhSourceDesc) == 8, "BhSourceDesc: align");
_Static_assert(offsetof(BhSourceDesc, kind) == 0, "BhSourceDesc.kind: offset");
_Static_assert(offsetof(BhSourceDesc, flags) == 4, "BhSourceDesc.flags: offset");
_Static_assert(offsetof(BhSourceDesc, w) == 8, "BhSourceDesc.w: offset");
_Static_assert(offsetof(BhSourceDesc, h) == 12, "BhSourceDesc.h: offset");
_Static_assert(offsetof(BhSourceDesc, fps_num) == 16, "BhSourceDesc.fps_num: offset");
_Static_assert(offsetof(BhSourceDesc, fps_den) == 20, "BhSourceDesc.fps_den: offset");
_Static_assert(offsetof(BhSourceDesc, device) == 24, "BhSourceDesc.device: offset");

typedef struct BhEffectDesc {
    uint32_t format;
    uint32_t uniform_bytes;
    uint32_t textures;
    uint32_t flags;
    uint64_t source_hash;
} BhEffectDesc;
_Static_assert(sizeof(BhEffectDesc) == 24, "BhEffectDesc: size");
_Static_assert(_Alignof(BhEffectDesc) == 8, "BhEffectDesc: align");
_Static_assert(offsetof(BhEffectDesc, format) == 0, "BhEffectDesc.format: offset");
_Static_assert(offsetof(BhEffectDesc, uniform_bytes) == 4, "BhEffectDesc.uniform_bytes: offset");
_Static_assert(offsetof(BhEffectDesc, textures) == 8, "BhEffectDesc.textures: offset");
_Static_assert(offsetof(BhEffectDesc, flags) == 12, "BhEffectDesc.flags: offset");
_Static_assert(offsetof(BhEffectDesc, source_hash) == 16, "BhEffectDesc.source_hash: offset");

typedef struct BhImageDesc {
    uint32_t w;
    uint32_t h;
    uint32_t format;
    uint32_t flags;
} BhImageDesc;
_Static_assert(sizeof(BhImageDesc) == 16, "BhImageDesc: size");
_Static_assert(_Alignof(BhImageDesc) == 4, "BhImageDesc: align");
_Static_assert(offsetof(BhImageDesc, w) == 0, "BhImageDesc.w: offset");
_Static_assert(offsetof(BhImageDesc, h) == 4, "BhImageDesc.h: offset");
_Static_assert(offsetof(BhImageDesc, format) == 8, "BhImageDesc.format: offset");
_Static_assert(offsetof(BhImageDesc, flags) == 12, "BhImageDesc.flags: offset");

typedef struct BhTargetDesc {
    uint32_t kind;
    uint32_t format;
    uint32_t w;
    uint32_t h;
    uint32_t color;
    uint32_t flags;
    uint64_t owner;
} BhTargetDesc;
_Static_assert(sizeof(BhTargetDesc) == 32, "BhTargetDesc: size");
_Static_assert(_Alignof(BhTargetDesc) == 8, "BhTargetDesc: align");
_Static_assert(offsetof(BhTargetDesc, kind) == 0, "BhTargetDesc.kind: offset");
_Static_assert(offsetof(BhTargetDesc, format) == 4, "BhTargetDesc.format: offset");
_Static_assert(offsetof(BhTargetDesc, w) == 8, "BhTargetDesc.w: offset");
_Static_assert(offsetof(BhTargetDesc, h) == 12, "BhTargetDesc.h: offset");
_Static_assert(offsetof(BhTargetDesc, color) == 16, "BhTargetDesc.color: offset");
_Static_assert(offsetof(BhTargetDesc, flags) == 20, "BhTargetDesc.flags: offset");
_Static_assert(offsetof(BhTargetDesc, owner) == 24, "BhTargetDesc.owner: offset");

typedef struct BhGfxStats {
    uint64_t frames;
    uint64_t skipped;
    uint64_t late;
    uint64_t gpu_ns_p50;
    uint64_t gpu_ns_p99;
    uint64_t readback_bytes;
    uint64_t texture_bytes;
} BhGfxStats;
_Static_assert(sizeof(BhGfxStats) == 56, "BhGfxStats: size");
_Static_assert(_Alignof(BhGfxStats) == 8, "BhGfxStats: align");
_Static_assert(offsetof(BhGfxStats, frames) == 0, "BhGfxStats.frames: offset");
_Static_assert(offsetof(BhGfxStats, skipped) == 8, "BhGfxStats.skipped: offset");
_Static_assert(offsetof(BhGfxStats, late) == 16, "BhGfxStats.late: offset");
_Static_assert(offsetof(BhGfxStats, gpu_ns_p50) == 24, "BhGfxStats.gpu_ns_p50: offset");
_Static_assert(offsetof(BhGfxStats, gpu_ns_p99) == 32, "BhGfxStats.gpu_ns_p99: offset");
_Static_assert(offsetof(BhGfxStats, readback_bytes) == 40, "BhGfxStats.readback_bytes: offset");
_Static_assert(offsetof(BhGfxStats, texture_bytes) == 48, "BhGfxStats.texture_bytes: offset");

typedef struct BhAudioDesc {
    uint32_t kind;
    uint32_t rate;
    uint32_t channels;
    uint32_t quantum;
    uint64_t app;
} BhAudioDesc;
_Static_assert(sizeof(BhAudioDesc) == 24, "BhAudioDesc: size");
_Static_assert(_Alignof(BhAudioDesc) == 8, "BhAudioDesc: align");
_Static_assert(offsetof(BhAudioDesc, kind) == 0, "BhAudioDesc.kind: offset");
_Static_assert(offsetof(BhAudioDesc, rate) == 4, "BhAudioDesc.rate: offset");
_Static_assert(offsetof(BhAudioDesc, channels) == 8, "BhAudioDesc.channels: offset");
_Static_assert(offsetof(BhAudioDesc, quantum) == 12, "BhAudioDesc.quantum: offset");
_Static_assert(offsetof(BhAudioDesc, app) == 16, "BhAudioDesc.app: offset");

typedef struct BhAudioStamp {
    uint64_t pts_ns;
    uint64_t frames_total;
    uint32_t rate;
    uint32_t dropped;
} BhAudioStamp;
_Static_assert(sizeof(BhAudioStamp) == 24, "BhAudioStamp: size");
_Static_assert(_Alignof(BhAudioStamp) == 8, "BhAudioStamp: align");
_Static_assert(offsetof(BhAudioStamp, pts_ns) == 0, "BhAudioStamp.pts_ns: offset");
_Static_assert(offsetof(BhAudioStamp, frames_total) == 8, "BhAudioStamp.frames_total: offset");
_Static_assert(offsetof(BhAudioStamp, rate) == 16, "BhAudioStamp.rate: offset");
_Static_assert(offsetof(BhAudioStamp, dropped) == 20, "BhAudioStamp.dropped: offset");

typedef struct BhVideoEncDesc {
    uint32_t codec;
    uint32_t backend;
    uint32_t w;
    uint32_t h;
    uint32_t fps_num;
    uint32_t fps_den;
    uint32_t bitrate_kbps;
    uint32_t max_kbps;
    uint32_t keyint_frames;
    uint32_t bframes;
    uint32_t rate_control;
    uint32_t profile;
    uint32_t format;
    uint32_t color;
    uint32_t flags;
    uint32_t queue;
} BhVideoEncDesc;
_Static_assert(sizeof(BhVideoEncDesc) == 64, "BhVideoEncDesc: size");
_Static_assert(_Alignof(BhVideoEncDesc) == 4, "BhVideoEncDesc: align");
_Static_assert(offsetof(BhVideoEncDesc, codec) == 0, "BhVideoEncDesc.codec: offset");
_Static_assert(offsetof(BhVideoEncDesc, backend) == 4, "BhVideoEncDesc.backend: offset");
_Static_assert(offsetof(BhVideoEncDesc, w) == 8, "BhVideoEncDesc.w: offset");
_Static_assert(offsetof(BhVideoEncDesc, h) == 12, "BhVideoEncDesc.h: offset");
_Static_assert(offsetof(BhVideoEncDesc, fps_num) == 16, "BhVideoEncDesc.fps_num: offset");
_Static_assert(offsetof(BhVideoEncDesc, fps_den) == 20, "BhVideoEncDesc.fps_den: offset");
_Static_assert(offsetof(BhVideoEncDesc, bitrate_kbps) == 24, "BhVideoEncDesc.bitrate_kbps: offset");
_Static_assert(offsetof(BhVideoEncDesc, max_kbps) == 28, "BhVideoEncDesc.max_kbps: offset");
_Static_assert(offsetof(BhVideoEncDesc, keyint_frames) == 32, "BhVideoEncDesc.keyint_frames: offset");
_Static_assert(offsetof(BhVideoEncDesc, bframes) == 36, "BhVideoEncDesc.bframes: offset");
_Static_assert(offsetof(BhVideoEncDesc, rate_control) == 40, "BhVideoEncDesc.rate_control: offset");
_Static_assert(offsetof(BhVideoEncDesc, profile) == 44, "BhVideoEncDesc.profile: offset");
_Static_assert(offsetof(BhVideoEncDesc, format) == 48, "BhVideoEncDesc.format: offset");
_Static_assert(offsetof(BhVideoEncDesc, color) == 52, "BhVideoEncDesc.color: offset");
_Static_assert(offsetof(BhVideoEncDesc, flags) == 56, "BhVideoEncDesc.flags: offset");
_Static_assert(offsetof(BhVideoEncDesc, queue) == 60, "BhVideoEncDesc.queue: offset");

typedef struct BhAudioEncDesc {
    uint32_t codec;
    uint32_t rate;
    uint32_t channels;
    uint32_t bitrate_kbps;
    uint32_t track;
    uint32_t queue;
} BhAudioEncDesc;
_Static_assert(sizeof(BhAudioEncDesc) == 24, "BhAudioEncDesc: size");
_Static_assert(_Alignof(BhAudioEncDesc) == 4, "BhAudioEncDesc: align");
_Static_assert(offsetof(BhAudioEncDesc, codec) == 0, "BhAudioEncDesc.codec: offset");
_Static_assert(offsetof(BhAudioEncDesc, rate) == 4, "BhAudioEncDesc.rate: offset");
_Static_assert(offsetof(BhAudioEncDesc, channels) == 8, "BhAudioEncDesc.channels: offset");
_Static_assert(offsetof(BhAudioEncDesc, bitrate_kbps) == 12, "BhAudioEncDesc.bitrate_kbps: offset");
_Static_assert(offsetof(BhAudioEncDesc, track) == 16, "BhAudioEncDesc.track: offset");
_Static_assert(offsetof(BhAudioEncDesc, queue) == 20, "BhAudioEncDesc.queue: offset");

typedef struct BhWebDesc {
    uint32_t engine;
    uint32_t w;
    uint32_t h;
    uint32_t fps;
    uint32_t flags;
    uint32_t reserved;
} BhWebDesc;
_Static_assert(sizeof(BhWebDesc) == 24, "BhWebDesc: size");
_Static_assert(_Alignof(BhWebDesc) == 4, "BhWebDesc: align");
_Static_assert(offsetof(BhWebDesc, engine) == 0, "BhWebDesc.engine: offset");
_Static_assert(offsetof(BhWebDesc, w) == 4, "BhWebDesc.w: offset");
_Static_assert(offsetof(BhWebDesc, h) == 8, "BhWebDesc.h: offset");
_Static_assert(offsetof(BhWebDesc, fps) == 12, "BhWebDesc.fps: offset");
_Static_assert(offsetof(BhWebDesc, flags) == 16, "BhWebDesc.flags: offset");
_Static_assert(offsetof(BhWebDesc, reserved) == 20, "BhWebDesc.reserved: offset");

typedef struct BhInput {
    uint32_t kind;
    uint32_t mods;
    float x;
    float y;
    float dx;
    float dy;
    uint32_t key;
    uint32_t text_utf32;
} BhInput;
_Static_assert(sizeof(BhInput) == 32, "BhInput: size");
_Static_assert(_Alignof(BhInput) == 4, "BhInput: align");
_Static_assert(offsetof(BhInput, kind) == 0, "BhInput.kind: offset");
_Static_assert(offsetof(BhInput, mods) == 4, "BhInput.mods: offset");
_Static_assert(offsetof(BhInput, x) == 8, "BhInput.x: offset");
_Static_assert(offsetof(BhInput, y) == 12, "BhInput.y: offset");
_Static_assert(offsetof(BhInput, dx) == 16, "BhInput.dx: offset");
_Static_assert(offsetof(BhInput, dy) == 20, "BhInput.dy: offset");
_Static_assert(offsetof(BhInput, key) == 24, "BhInput.key: offset");
_Static_assert(offsetof(BhInput, text_utf32) == 28, "BhInput.text_utf32: offset");

typedef struct BhSurface {
    uint32_t kind;
    uint32_t format;
    uint64_t handle;
    uint32_t w;
    uint32_t h;
    uint32_t flags;
    uint32_t reserved;
} BhSurface;
_Static_assert(sizeof(BhSurface) == 32, "BhSurface: size");
_Static_assert(_Alignof(BhSurface) == 8, "BhSurface: align");
_Static_assert(offsetof(BhSurface, kind) == 0, "BhSurface.kind: offset");
_Static_assert(offsetof(BhSurface, format) == 4, "BhSurface.format: offset");
_Static_assert(offsetof(BhSurface, handle) == 8, "BhSurface.handle: offset");
_Static_assert(offsetof(BhSurface, w) == 16, "BhSurface.w: offset");
_Static_assert(offsetof(BhSurface, h) == 20, "BhSurface.h: offset");
_Static_assert(offsetof(BhSurface, flags) == 24, "BhSurface.flags: offset");
_Static_assert(offsetof(BhSurface, reserved) == 28, "BhSurface.reserved: offset");

typedef struct BhSysStats {
    uint64_t cpu_time_ns;
    uint64_t wall_time_ns;
    uint64_t memory_bytes;
    uint64_t disk_free_bytes;
} BhSysStats;
_Static_assert(sizeof(BhSysStats) == 32, "BhSysStats: size");
_Static_assert(_Alignof(BhSysStats) == 8, "BhSysStats: align");
_Static_assert(offsetof(BhSysStats, cpu_time_ns) == 0, "BhSysStats.cpu_time_ns: offset");
_Static_assert(offsetof(BhSysStats, wall_time_ns) == 8, "BhSysStats.wall_time_ns: offset");
_Static_assert(offsetof(BhSysStats, memory_bytes) == 16, "BhSysStats.memory_bytes: offset");
_Static_assert(offsetof(BhSysStats, disk_free_bytes) == 24, "BhSysStats.disk_free_bytes: offset");

typedef struct BhWindowChrome {
    uint32_t caption_rgb;
    uint32_t text_rgb;
    uint32_t border_rgb;
    uint32_t flags;
    uint64_t owner;
} BhWindowChrome;
_Static_assert(sizeof(BhWindowChrome) == 24, "BhWindowChrome: size");
_Static_assert(_Alignof(BhWindowChrome) == 8, "BhWindowChrome: align");
_Static_assert(offsetof(BhWindowChrome, caption_rgb) == 0, "BhWindowChrome.caption_rgb: offset");
_Static_assert(offsetof(BhWindowChrome, text_rgb) == 4, "BhWindowChrome.text_rgb: offset");
_Static_assert(offsetof(BhWindowChrome, border_rgb) == 8, "BhWindowChrome.border_rgb: offset");
_Static_assert(offsetof(BhWindowChrome, flags) == 12, "BhWindowChrome.flags: offset");
_Static_assert(offsetof(BhWindowChrome, owner) == 16, "BhWindowChrome.owner: offset");

typedef struct BhTrayItem {
    uint32_t id;
    uint32_t flags;
    uint8_t label[96];
} BhTrayItem;
_Static_assert(sizeof(BhTrayItem) == 104, "BhTrayItem: size");
_Static_assert(_Alignof(BhTrayItem) == 4, "BhTrayItem: align");
_Static_assert(offsetof(BhTrayItem, id) == 0, "BhTrayItem.id: offset");
_Static_assert(offsetof(BhTrayItem, flags) == 4, "BhTrayItem.flags: offset");
_Static_assert(offsetof(BhTrayItem, label) == 8, "BhTrayItem.label: offset");

#endif
