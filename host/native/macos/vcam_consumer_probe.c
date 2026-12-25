#include <IOSurface/IOSurface.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#include "vcam_shared_mac.h"

int main(int argc, char **argv) {
    if (argc != 4) {
        return 2;
    }
    int descriptor = shm_open(argv[1], O_RDONLY);
    if (descriptor < 0) {
        return 3;
    }
    const BhMacVcamHeader *header = mmap(NULL, sizeof(*header), PROT_READ, MAP_SHARED, descriptor, 0);
    close(descriptor);
    if (header == MAP_FAILED || header->magic != BH_MAC_VCAM_MAGIC || header->version != BH_MAC_VCAM_VERSION) {
        return 4;
    }
    uint64_t version = 0;
    uint64_t seq = 0;
    uint64_t pts = 0;
    uint32_t surface_id = 0;
    do {
        version = atomic_load_explicit(&header->lock, memory_order_acquire);
        seq = atomic_load_explicit(&header->seq, memory_order_relaxed);
        pts = atomic_load_explicit(&header->pts_ns, memory_order_relaxed);
        surface_id = atomic_load_explicit(&header->surface_id, memory_order_relaxed);
        atomic_thread_fence(memory_order_acquire);
    } while ((version & 1u) != 0u || version != atomic_load_explicit(&header->lock, memory_order_relaxed));
    IOSurfaceRef surface = surface_id != 0u ? IOSurfaceLookup(surface_id) : NULL;
    if (surface == NULL) {
        return 5;
    }
    size_t width = IOSurfaceGetWidth(surface);
    size_t height = IOSurfaceGetHeight(surface);
    size_t x = strtoul(argv[2], NULL, 10);
    size_t y = strtoul(argv[3], NULL, 10);
    if (x >= width || y >= height || width != atomic_load(&header->width) || height != atomic_load(&header->height)) {
        return 6;
    }
    IOSurfaceIncrementUseCount(surface);
    IOSurfaceLock(surface, kIOSurfaceLockReadOnly, NULL);
    uint32_t pixel = 0;
    const uint8_t *base = IOSurfaceGetBaseAddress(surface);
    memcpy(&pixel, base + y * IOSurfaceGetBytesPerRow(surface) + x * 4u, sizeof(pixel));
    IOSurfaceUnlock(surface, kIOSurfaceLockReadOnly, NULL);
    IOSurfaceDecrementUseCount(surface);
    printf("%zu %zu %llu %llu %u %u\n", width, height, (unsigned long long)seq, (unsigned long long)pts, surface_id, pixel);
    CFRelease(surface);
    return 0;
}
