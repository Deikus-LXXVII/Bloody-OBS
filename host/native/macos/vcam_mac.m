#include <fcntl.h>
#include <stdio.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#import "mac_internal.h"
#include "vcam_shared_mac.h"

#define BH_MAC_VCAM_BUFFERS 3u
#define BH_MAC_VCAM_MAX_EDGE 16384u

static IOSurfaceRef bh_mac_vcam_surface(uint32_t width, uint32_t height) CF_RETURNS_RETAINED {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    NSDictionary *properties = @{
        (__bridge NSString *)kIOSurfaceWidth: @(width),
        (__bridge NSString *)kIOSurfaceHeight: @(height),
        (__bridge NSString *)kIOSurfaceBytesPerElement: @4,
        (__bridge NSString *)kIOSurfacePixelFormat: @(kCVPixelFormatType_32BGRA),
        (__bridge NSString *)kIOSurfaceIsGlobal: @YES
    };
#pragma clang diagnostic pop
    return IOSurfaceCreate((__bridge CFDictionaryRef)properties);
}

@implementation BhMacVirtualCam {
    IOSurfaceRef _surfaces[BH_MAC_VCAM_BUFFERS];
    id<MTLTexture> _textures[BH_MAC_VCAM_BUFFERS];
    BhMacVcamHeader *_header;
    char _name[32];
    uint32_t _published;
    uint64_t _nextTicket;
    uint64_t _lastPublishedTicket;
    BOOL _rendering[BH_MAC_VCAM_BUFFERS];
    BOOL _closed;
}

- (BOOL)createBuffers {
    id<MTLDevice> device = bh_mac_device();
    MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                          width:width
                                                                                         height:height
                                                                                      mipmapped:NO];
    descriptor.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    _published = BH_MAC_VCAM_BUFFERS;
    for (uint32_t index = 0; index < BH_MAC_VCAM_BUFFERS; ++index) {
        _surfaces[index] = bh_mac_vcam_surface(width, height);
        if (_surfaces[index] == NULL) {
            return NO;
        }
        _textures[index] = [device newTextureWithDescriptor:descriptor iosurface:_surfaces[index] plane:0];
        if (_textures[index] == nil) {
            return NO;
        }
    }
    return YES;
}

- (BOOL)createHeader {
    snprintf(_name, sizeof(_name), BH_MAC_VCAM_NAME_FORMAT, (unsigned)geteuid(), (int)getpid());
    shm_unlink(_name);
    int descriptor = shm_open(_name, O_CREAT | O_EXCL | O_RDWR, 0600);
    if (descriptor < 0) {
        return NO;
    }
    void *mapping = ftruncate(descriptor, sizeof(BhMacVcamHeader)) == 0
        ? mmap(NULL, sizeof(BhMacVcamHeader), PROT_READ | PROT_WRITE, MAP_SHARED, descriptor, 0)
        : MAP_FAILED;
    close(descriptor);
    if (mapping == MAP_FAILED) {
        shm_unlink(_name);
        return NO;
    }
    _header = mapping;
    _header->version = BH_MAC_VCAM_VERSION;
    atomic_store(&_header->width, width);
    atomic_store(&_header->height, height);
    atomic_store(&_header->pixel_format, kCVPixelFormatType_32BGRA);
    atomic_store_explicit(&_header->magic, BH_MAC_VCAM_MAGIC, memory_order_release);
    return YES;
}

- (id<MTLTexture>)acquireBackTexture:(uint32_t *)index ticket:(uint64_t *)ticket {
    @synchronized(self) {
        for (uint32_t back = 0; !_closed && back < BH_MAC_VCAM_BUFFERS; ++back) {
            if (back != _published && !_rendering[back] && !IOSurfaceIsInUse(_surfaces[back])) {
                _rendering[back] = YES;
                _nextTicket += 1u;
                *index = back;
                *ticket = _nextTicket;
                return _textures[back];
            }
        }
        return nil;
    }
}

- (void)finishBuffer:(uint32_t)index ticket:(uint64_t)ticket ptsNs:(uint64_t)ptsNs completed:(BOOL)completed {
    @synchronized(self) {
        _rendering[index] = NO;
        if (_closed || !completed || ticket <= _lastPublishedTicket) {
            return;
        }
        _lastPublishedTicket = ticket;
        _published = index;
        uint64_t version = atomic_load_explicit(&_header->lock, memory_order_relaxed);
        atomic_store_explicit(&_header->lock, version + 1u, memory_order_relaxed);
        atomic_thread_fence(memory_order_release);
        atomic_store_explicit(&_header->surface_id, IOSurfaceGetID(_surfaces[index]), memory_order_relaxed);
        atomic_store_explicit(&_header->pts_ns, ptsNs, memory_order_relaxed);
        atomic_fetch_add_explicit(&_header->seq, 1u, memory_order_relaxed);
        atomic_store_explicit(&_header->lock, version + 2u, memory_order_release);
    }
}

- (void)close {
    @synchronized(self) {
        if (_closed) {
            return;
        }
        _closed = YES;
        if (_header != NULL) {
            atomic_store(&_header->surface_id, 0u);
            munmap(_header, sizeof(*_header));
            _header = NULL;
            shm_unlink(_name);
        }
    }
}

- (void)dealloc {
    [self close];
    for (uint32_t index = 0; index < BH_MAC_VCAM_BUFFERS; ++index) {
        _textures[index] = nil;
        if (_surfaces[index] != NULL) {
            CFRelease(_surfaces[index]);
        }
    }
}
@end

static NSObject *bh_mac_vcam_gate(void) {
    static NSObject *gate;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gate = [[NSObject alloc] init];
    });
    return gate;
}

uint64_t bh_vcam_open(const BhTargetDesc *desc) {
    @autoreleasepool {
        if (desc == NULL || desc->kind != BH_TARGET_VCAM || desc->w == 0u || desc->h == 0u
            || desc->w > BH_MAC_VCAM_MAX_EDGE || desc->h > BH_MAC_VCAM_MAX_EDGE || bh_mac_device() == nil) {
            bh_common_set_error("virtual camera needs a VCAM target descriptor with a size");
            return 0u;
        }
        @synchronized(bh_mac_vcam_gate()) {
            if (bh_mac_objects(BhMacVirtualCam.class).count > 0u) {
                bh_common_set_error("a virtual camera is already open");
                return 0u;
            }
            BhMacVirtualCam *camera = [[BhMacVirtualCam alloc] init];
            camera->width = desc->w;
            camera->height = desc->h;
            if (![camera createBuffers] || ![camera createHeader]) {
                bh_common_set_error("cannot create the virtual camera surfaces and shared header");
                return 0u;
            }
            camera->handle = bh_mac_register(camera);
            return camera->handle;
        }
    }
}

void bh_vcam_close(uint64_t vcam) {
    @autoreleasepool {
        @synchronized(bh_mac_vcam_gate()) {
            [(BhMacVirtualCam *)bh_mac_claim(vcam, BhMacVirtualCam.class) close];
        }
    }
}

void bh_mac_vcam_close_all(void) {
    for (BhMacVirtualCam *camera in bh_mac_objects(BhMacVirtualCam.class)) {
        bh_vcam_close(camera->handle);
    }
}
