#ifndef BLOODY_VCAM_SHARED_WIN_H
#define BLOODY_VCAM_SHARED_WIN_H

#include <assert.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
#include <atomic>
typedef std::atomic<uint32_t> BhVcamAtomic32;
typedef std::atomic<uint64_t> BhVcamAtomic64;
#else
#include <stdatomic.h>
typedef _Atomic uint32_t BhVcamAtomic32;
typedef _Atomic uint64_t BhVcamAtomic64;
#endif

#define BH_VCAM_MAGIC 0x53424f42u
#define BH_VCAM_VERSION 1u
#define BH_VCAM_MAX_WIDTH 3840u
#define BH_VCAM_MAX_HEIGHT 2160u
#define BH_VCAM_ACTIVE_NAME L"Local\\BloodyOBS_VCam_Active"
#define BH_VCAM_RING_PREFIX L"Local\\BloodyOBS_VCam_"
#define BH_VCAM_READER_NAME L"Local\\BloodyOBS_VCam_Reader"
#define BH_VCAM_READER_VERSION 1u
#define BH_VCAM_READER_TIMEOUT_MS 2000u
#define BH_VCAM_OPEN_GRACE_MS 10000u
#define BH_VCAM_OPENING_HEARTBEAT(now_ms) ((now_ms) + BH_VCAM_OPEN_GRACE_MS - BH_VCAM_READER_TIMEOUT_MS)
#define BH_VCAM_READER_ACTIVE(now_ms, heartbeat_ms) \
    ((now_ms) < (heartbeat_ms) || (now_ms) - (heartbeat_ms) < BH_VCAM_READER_TIMEOUT_MS)

typedef struct BhVcamActive {
    BhVcamAtomic32 magic;
    uint32_t version;
    BhVcamAtomic32 process;
    uint32_t width;
    uint32_t height;
    uint32_t format;
    BhVcamAtomic64 generation;
} BhVcamActive;

typedef struct BhVcamRing {
    BhVcamAtomic32 magic;
    uint32_t version;
    uint32_t width;
    uint32_t height;
    uint32_t format;
    uint32_t stride;
    uint32_t buffer_bytes;
    BhVcamAtomic32 front;
    BhVcamAtomic64 sequence;
    BhVcamAtomic64 pts_ns[2];
    BhVcamAtomic64 generation;
} BhVcamRing;

typedef struct BhVcamReader {
    BhVcamAtomic32 magic;
    uint32_t version;
    BhVcamAtomic64 heartbeat_ms;
} BhVcamReader;

static_assert(sizeof(BhVcamActive) == 32, "BhVcamActive: size");
static_assert(offsetof(BhVcamActive, process) == 8, "BhVcamActive: process");
static_assert(offsetof(BhVcamActive, generation) == 24, "BhVcamActive: generation");
static_assert(sizeof(BhVcamRing) == 64, "BhVcamRing: size");
static_assert(offsetof(BhVcamRing, front) == 28, "BhVcamRing: front");
static_assert(offsetof(BhVcamRing, sequence) == 32, "BhVcamRing: sequence");
static_assert(offsetof(BhVcamRing, pts_ns) == 40, "BhVcamRing: pts_ns");
static_assert(offsetof(BhVcamRing, generation) == 56, "BhVcamRing: generation");
static_assert(sizeof(BhVcamReader) == 16, "BhVcamReader: size");
static_assert(offsetof(BhVcamReader, heartbeat_ms) == 8, "BhVcamReader: heartbeat_ms");
static_assert(BH_VCAM_READER_ACTIVE(10000ull, 10000ull), "a reader that just beat is active");
static_assert(BH_VCAM_READER_ACTIVE(11999ull, 10000ull), "a reader stays active until the timeout");
static_assert(!BH_VCAM_READER_ACTIVE(12000ull, 10000ull), "a silent reader is idle at the timeout");
static_assert(BH_VCAM_READER_ACTIVE(9999ull, 10000ull), "a beat ahead of the sampled clock is active");
static_assert(BH_VCAM_READER_ACTIVE(19999ull, BH_VCAM_OPENING_HEARTBEAT(10000ull)), "a new camera serves for the whole grace period");
static_assert(!BH_VCAM_READER_ACTIVE(20000ull, BH_VCAM_OPENING_HEARTBEAT(10000ull)), "a new camera without a reader idles after the grace period");

#endif
