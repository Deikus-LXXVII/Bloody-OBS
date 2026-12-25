#ifndef BLOODY_HOST_VCAM_SHARED_MAC_H
#define BLOODY_HOST_VCAM_SHARED_MAC_H

#include <stdatomic.h>
#include <stdint.h>

#define BH_MAC_VCAM_NAME_FORMAT "/bobs_vcam_%u_%d"
#define BH_MAC_VCAM_MAGIC 0x4d434842u
#define BH_MAC_VCAM_VERSION 2u

typedef struct BhMacVcamHeader {
    _Atomic uint32_t magic;
    uint32_t version;
    _Atomic uint64_t lock;
    _Atomic uint64_t seq;
    _Atomic uint64_t pts_ns;
    _Atomic uint32_t width;
    _Atomic uint32_t height;
    _Atomic uint32_t pixel_format;
    _Atomic uint32_t surface_id;
} BhMacVcamHeader;

#endif
