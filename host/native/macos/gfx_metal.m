#include <os/lock.h>
#include <stdlib.h>
#include <string.h>
#import "mac_internal.h"

#define BH_MAC_MOST_IDLE_ENCODE_BUFFERS 4u
#define BH_MAC_BLEND_MODES 7u
#define BH_MAC_FRAMES_IN_FLIGHT 3
#define BH_MAC_TIMING_SAMPLES 512u
#define BH_MAC_TIMING_WARMUP_SAMPLES 8u
#define BH_MAC_TIMING_REFRESH_NS 250000000ull
#define BH_MAC_SAMPLER_POINT 0u
#define BH_MAC_LOAD_CLEAR 1u
#define BH_MAC_SOLID_UNIFORM_BYTES 4u
#define BH_MAC_INLINE_UNIFORM_LIMIT 4096u
#define BH_MAC_EFFECT_TEXTURE_LIMIT 2u

typedef struct BhMacItemUniforms {
    float linear[4];
    float translate[2];
    float source_size[2];
    float uv[4];
    float target_size[2];
    float opacity;
    uint32_t premultiplied;
    uint32_t flipped;
    uint32_t reserved[3];
    float color[4];
} BhMacItemUniforms;

typedef struct BhMacEffectFrame {
    float resolution[2];
    float time;
    float dpr;
    float pointer[2];
    float seed;
    float padding;
} BhMacEffectFrame;

typedef struct BhMacConvertUniforms {
    uint32_t full_range;
    uint32_t flipped;
} BhMacConvertUniforms;

typedef struct BhMacUniformBytes {
    const uint8_t *bytes;
    size_t length;
} BhMacUniformBytes;

static NSString *const BH_MAC_SHADERS = @""
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "struct Item { float4 linear; float2 translate; float2 sourceSize; float4 uv; float2 targetSize; float opacity; uint premultiplied; uint flipped; packed_uint3 reserved; float4 color; };\n"
    "struct Convert { uint fullRange; uint flipped; };\n"
    "struct Fragment { float4 position [[position]]; float2 uv; };\n"
    "vertex Fragment bh_quad(uint vertexId [[vertex_id]], constant Item &item [[buffer(0)]]) {\n"
    "    float2 corner = float2(vertexId & 1, vertexId >> 1);\n"
    "    float2 local = corner * item.sourceSize;\n"
    "    float2 pixel = float2(item.linear.x * local.x + item.linear.z * local.y, item.linear.y * local.x + item.linear.w * local.y) + item.translate;\n"
    "    Fragment result;\n"
    "    result.position = float4(pixel.x / item.targetSize.x * 2.0 - 1.0, 1.0 - pixel.y / item.targetSize.y * 2.0, 0.0, 1.0);\n"
    "    result.uv = mix(item.uv.xy, item.uv.zw, corner);\n"
    "    if (item.flipped != 0) { result.uv.y = 1.0 - result.uv.y; }\n"
    "    return result;\n"
    "}\n"
    "fragment float4 bh_sample_rgba(Fragment in [[stage_in]], constant Item &item [[buffer(0)]], texture2d<float> source [[texture(0)]], sampler filtering [[sampler(0)]]) {\n"
    "    float4 color = source.sample(filtering, in.uv);\n"
    "    if (item.premultiplied == 0) { color.rgb *= color.a; }\n"
    "    return color * item.opacity;\n"
    "}\n"
    "fragment float4 bh_sample_nv12(Fragment in [[stage_in]], constant Item &item [[buffer(0)]], texture2d<float> luma [[texture(0)]], texture2d<float> chroma [[texture(1)]], sampler filtering [[sampler(0)]]) {\n"
    "    float y = (luma.sample(filtering, in.uv).r - 16.0 / 255.0) * 255.0 / 219.0;\n"
    "    float2 c = (chroma.sample(filtering, in.uv).rg - 128.0 / 255.0) * 255.0 / 224.0;\n"
    "    float3 rgb = float3(y + 1.5748 * c.y, y - 0.1873 * c.x - 0.4681 * c.y, y + 1.8556 * c.x);\n"
    "    return float4(saturate(rgb), 1.0) * item.opacity;\n"
    "}\n"
    "fragment float4 bh_solid(Fragment in [[stage_in]], constant Item &item [[buffer(0)]]) {\n"
    "    return float4(item.premultiplied != 0 ? item.color.rgb : item.color.rgb * item.color.a, item.color.a) * item.opacity;\n"
    "}\n"
    "fragment float4 bh_straight(Fragment in [[stage_in]], constant Item &item [[buffer(0)]], texture2d<float> source [[texture(0)]], sampler filtering [[sampler(0)]]) {\n"
    "    float4 color = source.sample(filtering, in.uv);\n"
    "    if (item.premultiplied != 0 && color.a > 0.0) { color.rgb = saturate(color.rgb / color.a); }\n"
    "    return color;\n"
    "}\n"
    "vertex float4 bh_fullscreen(uint vertexId [[vertex_id]]) {\n"
    "    float2 corner = float2((vertexId << 1) & 2, vertexId & 2);\n"
    "    return float4(corner * 2.0 - 1.0, 0.0, 1.0);\n"
    "}\n"
    "kernel void bh_rgba_to_nv12(texture2d<float> source [[texture(0)]], texture2d<float, access::write> luma [[texture(1)]], texture2d<float, access::write> chroma [[texture(2)]], constant Convert &convert [[buffer(0)]], uint2 cell [[thread_position_in_grid]]) {\n"
    "    constexpr sampler filtering(filter::linear, address::clamp_to_edge);\n"
    "    float2 lumaSize = float2(luma.get_width(), luma.get_height());\n"
    "    float3 sum = float3(0.0);\n"
    "    for (uint index = 0; index < 4; ++index) {\n"
    "        uint2 pixel = cell * 2 + uint2(index & 1, index >> 1);\n"
    "        float2 uv = (float2(pixel) + 0.5) / lumaSize;\n"
    "        if (convert.flipped != 0) { uv.y = 1.0 - uv.y; }\n"
    "        float3 rgb = source.sample(filtering, uv).rgb;\n"
    "        sum += rgb;\n"
    "        float y = dot(rgb, float3(0.2126, 0.7152, 0.0722));\n"
    "        luma.write(float4(convert.fullRange != 0 ? y : 16.0 / 255.0 + y * 219.0 / 255.0), pixel);\n"
    "    }\n"
    "    float3 average = sum * 0.25;\n"
    "    float y = dot(average, float3(0.2126, 0.7152, 0.0722));\n"
    "    float2 difference = float2((average.b - y) / 1.8556, (average.r - y) / 1.5748);\n"
    "    float scale = convert.fullRange != 0 ? 1.0 : 224.0 / 255.0;\n"
    "    chroma.write(float4(difference * scale + 128.0 / 255.0, 0.0, 0.0), cell);\n"
    "}\n";

static id<MTLDevice> g_device;
static id<MTLCommandQueue> g_queue;
static CVMetalTextureCacheRef g_texture_cache;
static id<MTLRenderPipelineState> g_rgba_pipelines[BH_MAC_BLEND_MODES];
static id<MTLRenderPipelineState> g_nv12_pipelines[BH_MAC_BLEND_MODES];
static id<MTLRenderPipelineState> g_solid_pipelines[BH_MAC_BLEND_MODES];
static id<MTLComputePipelineState> g_convert_pipeline;
static id<MTLRenderPipelineState> g_straight_rgba_pipeline;
static id<MTLRenderPipelineState> g_straight_nv12_pipeline;
static id<MTLFunction> g_fullscreen_vertex;
static NSMutableArray<BhMacTexture *> *g_scratch;
static os_unfair_lock g_scratch_lock = OS_UNFAIR_LOCK_INIT;
static NSMutableDictionary<NSString *, NSValue *> *g_shared_pools;
static os_unfair_lock g_shared_pool_lock = OS_UNFAIR_LOCK_INIT;
static id<MTLSamplerState> g_point_sampler;
static id<MTLSamplerState> g_linear_sampler;
static dispatch_semaphore_t g_in_flight;
static os_unfair_lock g_timing_lock = OS_UNFAIR_LOCK_INIT;
static uint64_t g_gpu_samples[BH_MAC_TIMING_SAMPLES];
static uint64_t g_gpu_sample_count;
static uint64_t g_cached_sample_count;
static uint64_t g_cached_gpu_ns_p50;
static uint64_t g_cached_gpu_ns_p99;
static uint64_t g_last_sort_ns;
static _Atomic uint64_t g_frames;
static _Atomic uint64_t g_skipped;
static _Atomic uint64_t g_late;
static _Atomic uint64_t g_lost_frames;
static _Atomic uint64_t g_readback_bytes;
static _Atomic uint64_t g_texture_bytes;

@implementation BhMacTexture
- (void)dealloc {
    atomic_fetch_sub_explicit(&g_texture_bytes, ownedBytes, memory_order_relaxed);
}
@end

@implementation BhMacPlanes
@end

@interface BhMacEffect : NSObject {
@public
    id<MTLRenderPipelineState> pipeline;
    id<MTLRenderPipelineState> compositePipeline;
    uint32_t uniformBytes;
    BOOL needsAux;
}
@end

@implementation BhMacEffect
@end

@implementation BhMacConvertedFrame
- (void)dealloc {
    CVPixelBufferRelease(pixelBuffer);
}
@end

@interface BhMacEncodeJob : NSObject {
@public
    BhMacVideoEncoder *encoder;
    BhMacTexture *convertedSource;
    BhMacConvertedFrame *convertedFrame;
    CVPixelBufferRef pixelBuffer;
    uint64_t ptsNs;
    uint32_t convert;
    BOOL reusedConverted;
    BOOL fromSharedPool;
    BOOL keyframe;
}
@end

@implementation BhMacEncodeJob
- (void)dealloc {
    CVPixelBufferRelease(pixelBuffer);
}
@end

@class BhMacScratchFrame;
@class BhMacPreviewFrame;
@class BhMacCameraFrame;
@class BhMacTexelProbe;

@interface BhMacFrameWork : NSObject {
@public
    id<MTLCommandBuffer> commands;
    BhMacScratchFrame *scratch;
    const BhTargetPass *passes;
    size_t passCount;
    const BhDrawItem *items;
    BhMacUniformBytes uniforms;
    NSMutableArray *held;
    NSMutableArray<BhMacEncodeJob *> *jobs;
    NSMutableArray<BhMacPreviewFrame *> *previews;
    NSMutableArray<BhMacCameraFrame *> *cameras;
    NSMutableArray<BhMacTexelProbe *> *probes;
}
@end

@implementation BhMacFrameWork
- (instancetype)init {
    self = [super init];
    if (self != nil) {
        held = [NSMutableArray array];
        jobs = [NSMutableArray array];
        previews = [NSMutableArray array];
        cameras = [NSMutableArray array];
        probes = [NSMutableArray array];
    }
    return self;
}
@end

static void bh_mac_set_blend(MTLRenderPipelineColorAttachmentDescriptor *color, uint32_t mode) {
    color.blendingEnabled = YES;
    color.rgbBlendOperation = MTLBlendOperationAdd;
    color.alphaBlendOperation = MTLBlendOperationAdd;
    color.sourceRGBBlendFactor = MTLBlendFactorOne;
    color.sourceAlphaBlendFactor = MTLBlendFactorOne;
    color.destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    color.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    switch (mode) {
        case 1u:
            color.destinationRGBBlendFactor = MTLBlendFactorOne;
            color.destinationAlphaBlendFactor = MTLBlendFactorOne;
            break;
        case 2u:
            color.rgbBlendOperation = MTLBlendOperationReverseSubtract;
            color.destinationRGBBlendFactor = MTLBlendFactorOne;
            color.sourceAlphaBlendFactor = MTLBlendFactorZero;
            color.destinationAlphaBlendFactor = MTLBlendFactorOne;
            break;
        case 3u:
            color.destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceColor;
            break;
        case 4u:
            color.sourceRGBBlendFactor = MTLBlendFactorDestinationColor;
            break;
        case 5u:
            color.rgbBlendOperation = MTLBlendOperationMax;
            break;
        case 6u:
            color.rgbBlendOperation = MTLBlendOperationMin;
            break;
        default:
            break;
    }
}

static bool bh_mac_build_pipelines(NSError **error) {
    id<MTLLibrary> library = [g_device newLibraryWithSource:BH_MAC_SHADERS options:nil error:error];
    if (library == nil) {
        return false;
    }
    MTLRenderPipelineDescriptor *descriptor = [[MTLRenderPipelineDescriptor alloc] init];
    descriptor.vertexFunction = [library newFunctionWithName:@"bh_quad"];
    descriptor.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    for (uint32_t mode = 0; mode < BH_MAC_BLEND_MODES; ++mode) {
        bh_mac_set_blend(descriptor.colorAttachments[0], mode);
        descriptor.fragmentFunction = [library newFunctionWithName:@"bh_sample_rgba"];
        g_rgba_pipelines[mode] = [g_device newRenderPipelineStateWithDescriptor:descriptor error:error];
        descriptor.fragmentFunction = [library newFunctionWithName:@"bh_sample_nv12"];
        g_nv12_pipelines[mode] = [g_device newRenderPipelineStateWithDescriptor:descriptor error:error];
        descriptor.fragmentFunction = [library newFunctionWithName:@"bh_solid"];
        g_solid_pipelines[mode] = [g_device newRenderPipelineStateWithDescriptor:descriptor error:error];
        if (g_rgba_pipelines[mode] == nil || g_nv12_pipelines[mode] == nil || g_solid_pipelines[mode] == nil) {
            return false;
        }
    }
    g_fullscreen_vertex = [library newFunctionWithName:@"bh_fullscreen"];
    descriptor.colorAttachments[0].blendingEnabled = NO;
    descriptor.fragmentFunction = [library newFunctionWithName:@"bh_straight"];
    g_straight_rgba_pipeline = [g_device newRenderPipelineStateWithDescriptor:descriptor error:error];
    descriptor.fragmentFunction = [library newFunctionWithName:@"bh_sample_nv12"];
    g_straight_nv12_pipeline = [g_device newRenderPipelineStateWithDescriptor:descriptor error:error];
    if (g_straight_rgba_pipeline == nil || g_straight_nv12_pipeline == nil) {
        return false;
    }
    g_convert_pipeline = [g_device newComputePipelineStateWithFunction:[library newFunctionWithName:@"bh_rgba_to_nv12"]
                                                                 error:error];
    return g_convert_pipeline != nil;
}

static id<MTLSamplerState> bh_mac_sampler(MTLSamplerMinMagFilter filter) {
    MTLSamplerDescriptor *descriptor = [[MTLSamplerDescriptor alloc] init];
    descriptor.minFilter = filter;
    descriptor.magFilter = filter;
    descriptor.sAddressMode = MTLSamplerAddressModeClampToEdge;
    descriptor.tAddressMode = MTLSamplerAddressModeClampToEdge;
    return [g_device newSamplerStateWithDescriptor:descriptor];
}

bool bh_mac_gfx_start(void) {
    static dispatch_once_t once;
    static bool ready = false;
    dispatch_once(&once, ^{
        @autoreleasepool {
            g_device = MTLCreateSystemDefaultDevice();
            g_queue = [g_device newCommandQueue];
            if (g_queue == nil
                || CVMetalTextureCacheCreate(kCFAllocatorDefault, NULL, g_device, NULL, &g_texture_cache) != kCVReturnSuccess) {
                return;
            }
            NSError *error = nil;
            if (!bh_mac_build_pipelines(&error)) {
                NSLog(@"bloody host: Metal pipeline build failed: %@", error);
                return;
            }
            g_point_sampler = bh_mac_sampler(MTLSamplerMinMagFilterNearest);
            g_linear_sampler = bh_mac_sampler(MTLSamplerMinMagFilterLinear);
            g_in_flight = dispatch_semaphore_create(BH_MAC_FRAMES_IN_FLIGHT);
            ready = true;
        }
    });
    if (!ready) {
        bh_common_set_error("Metal device initialization failed");
    }
    return ready;
}

id<MTLDevice> bh_mac_device(void) {
    return bh_mac_gfx_start() ? g_device : nil;
}

void bh_mac_count_readback(uint64_t bytes) {
    atomic_fetch_add_explicit(&g_readback_bytes, bytes, memory_order_relaxed);
}

static id<MTLTexture> bh_mac_plane_texture(IOSurfaceRef surface, MTLPixelFormat format, size_t plane, size_t width, size_t height) {
    MTLTextureDescriptor *descriptor =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:width height:height mipmapped:NO];
    descriptor.usage = MTLTextureUsageShaderRead;
    return [g_device newTextureWithDescriptor:descriptor iosurface:surface plane:plane];
}

BhMacTexture *bh_mac_texture_from_surface(IOSurfaceRef surface) {
    if (!bh_mac_gfx_start()) {
        return nil;
    }
    BhMacTexture *texture = [[BhMacTexture alloc] init];
    texture->width = (uint32_t)IOSurfaceGetWidth(surface);
    texture->height = (uint32_t)IOSurfaceGetHeight(surface);
    if (IOSurfaceGetPlaneCount(surface) == 2u) {
        texture->primary = bh_mac_plane_texture(surface, MTLPixelFormatR8Unorm, 0u, texture->width, texture->height);
        texture->chroma = bh_mac_plane_texture(surface, MTLPixelFormatRG8Unorm, 1u,
                                               IOSurfaceGetWidthOfPlane(surface, 1u), IOSurfaceGetHeightOfPlane(surface, 1u));
        return texture->primary != nil && texture->chroma != nil ? texture : nil;
    }
    texture->primary = bh_mac_plane_texture(surface, MTLPixelFormatBGRA8Unorm, 0u, texture->width, texture->height);
    return texture->primary != nil ? texture : nil;
}

static id<MTLTexture> bh_mac_new_color_texture(uint32_t width, uint32_t height, MTLPixelFormat format, MTLTextureUsage usage) {
    MTLTextureDescriptor *descriptor =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:width height:height mipmapped:NO];
    descriptor.usage = usage;
    descriptor.storageMode = (usage & MTLTextureUsageRenderTarget) != 0 ? MTLStorageModePrivate : MTLStorageModeShared;
    return [g_device newTextureWithDescriptor:descriptor];
}

static BhMacTexture *bh_mac_owned_texture(id<MTLTexture> primary, uint32_t width, uint32_t height, BOOL premultiplied) {
    if (primary == nil) {
        return nil;
    }
    BhMacTexture *texture = [[BhMacTexture alloc] init];
    texture->primary = primary;
    texture->width = width;
    texture->height = height;
    texture->premultiplied = premultiplied;
    texture->ownedBytes = (uint64_t)width * height * 4u;
    atomic_fetch_add_explicit(&g_texture_bytes, texture->ownedBytes, memory_order_relaxed);
    return texture;
}

static uint64_t bh_mac_register_owned(id<MTLTexture> primary, uint32_t width, uint32_t height, BOOL premultiplied) {
    BhMacTexture *texture = bh_mac_owned_texture(primary, width, height, premultiplied);
    if (texture == nil) {
        bh_common_set_error("Metal texture allocation failed");
        return 0u;
    }
    return bh_mac_register(texture);
}

static id<MTLLibrary> bh_mac_effect_library(NSString *source, NSError **error) {
    MTLCompileOptions *options = [[MTLCompileOptions alloc] init];
#if MAC_OS_X_VERSION_MIN_REQUIRED >= 150000
    options.mathMode = MTLMathModeSafe;
#else
    if (@available(macOS 15.0, *)) {
        options.mathMode = MTLMathModeSafe;
    } else {
        options.fastMathEnabled = NO;
    }
#endif
    return [g_device newLibraryWithSource:source options:options error:error];
}

static bool bh_mac_accept_buffer(BhMacEffect *effect, id<MTLBufferBinding> buffer) {
    if (buffer.index == 0u) {
        return buffer.bufferDataSize <= sizeof(BhMacEffectFrame);
    }
    if (buffer.index != 1u || buffer.bufferDataSize > BH_MAC_INLINE_UNIFORM_LIMIT) {
        return false;
    }
    effect->uniformBytes = MAX(effect->uniformBytes, (uint32_t)buffer.bufferDataSize);
    return true;
}

static bool bh_mac_accept_texture(BhMacEffect *effect, id<MTLTextureBinding> texture) {
    if (texture.index > 1u || texture.textureType != MTLTextureType2D) {
        return false;
    }
    if (texture.index == 1u) {
        effect->needsAux = YES;
    }
    return true;
}

static bool bh_mac_reflect_effect(BhMacEffect *effect, MTLRenderPipelineReflection *reflection) {
    for (id<MTLBinding> binding in reflection.vertexBindings) {
        if (binding.used) {
            return false;
        }
    }
    for (id<MTLBinding> binding in reflection.fragmentBindings) {
        if (!binding.used) {
            continue;
        }
        bool accepted = false;
        if (binding.type == MTLBindingTypeBuffer) {
            accepted = bh_mac_accept_buffer(effect, (id<MTLBufferBinding>)binding);
        } else if (binding.type == MTLBindingTypeTexture) {
            accepted = bh_mac_accept_texture(effect, (id<MTLTextureBinding>)binding);
        }
        if (!accepted) {
            return false;
        }
    }
    return true;
}

uint64_t bh_gfx_effect(const BhEffectDesc *desc, const uint8_t *code, size_t code_len) {
    @autoreleasepool {
        if (desc == NULL || code == NULL || code_len == 0u || !bh_mac_gfx_start()) {
            bh_common_set_error("custom effect needs a descriptor and Metal source");
            return 0u;
        }
        if (desc->format > BH_IMAGE_BGRA8 || desc->textures > BH_MAC_EFFECT_TEXTURE_LIMIT
            || desc->uniform_bytes > BH_MAC_INLINE_UNIFORM_LIMIT) {
            bh_common_set_error("custom effect asks for an unsupported format, too many textures or too many uniform bytes");
            return 0u;
        }
        NSString *source = [[NSString alloc] initWithBytes:code length:code_len encoding:NSUTF8StringEncoding];
        NSError *error = nil;
        id<MTLLibrary> library = source != nil ? bh_mac_effect_library(source, &error) : nil;
        id<MTLFunction> fragment = [library newFunctionWithName:@"effect_fs"] ?: [library newFunctionWithName:@"shader_fs"];
        if (fragment == nil) {
            NSString *reason = error.localizedDescription ?: @"no effect_fs or shader_fs entry point";
            bh_common_set_error([NSString stringWithFormat:@"Metal effect rejected: %@", reason].UTF8String);
            return 0u;
        }
        MTLRenderPipelineDescriptor *descriptor = [[MTLRenderPipelineDescriptor alloc] init];
        descriptor.vertexFunction = [library newFunctionWithName:@"shader_vs"] ?: g_fullscreen_vertex;
        descriptor.fragmentFunction = fragment;
        descriptor.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        BhMacEffect *effect = [[BhMacEffect alloc] init];
        MTLRenderPipelineReflection *reflection = nil;
        effect->pipeline = [g_device newRenderPipelineStateWithDescriptor:descriptor
                                                                  options:MTLPipelineOptionBindingInfo
                                                               reflection:&reflection
                                                                    error:&error];
        if (effect->pipeline == nil) {
            bh_common_set_error([NSString stringWithFormat:@"Metal effect pipeline failed: %@",
                                                           error.localizedDescription].UTF8String);
            return 0u;
        }
        bh_mac_set_blend(descriptor.colorAttachments[0], 0u);
        descriptor.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
        effect->compositePipeline = [g_device newRenderPipelineStateWithDescriptor:descriptor error:&error];
        if (effect->compositePipeline == nil) {
            bh_common_set_error([NSString stringWithFormat:@"Metal effect pipeline failed: %@",
                                                           error.localizedDescription].UTF8String);
            return 0u;
        }
        effect->uniformBytes = desc->uniform_bytes;
        if (!bh_mac_reflect_effect(effect, reflection)) {
            bh_common_set_error("custom effect binds resources the host does not provide");
            return 0u;
        }
        return bh_mac_register(effect);
    }
}

uint64_t bh_gfx_image(const BhImageDesc *desc, const uint8_t *pixels, size_t len) {
    @autoreleasepool {
        if (desc == NULL || pixels == NULL || desc->w == 0u || desc->h == 0u || desc->w > 16384u || desc->h > 16384u
            || desc->format > 1u || len < (size_t)desc->w * desc->h * 4u || !bh_mac_gfx_start()) {
            bh_common_set_error("invalid image: expected RGBA8 (format 0) or BGRA8 (format 1) with w*h*4 bytes");
            return 0u;
        }
        MTLPixelFormat format = desc->format == 0u ? MTLPixelFormatRGBA8Unorm : MTLPixelFormatBGRA8Unorm;
        id<MTLTexture> texture = bh_mac_new_color_texture(desc->w, desc->h, format, MTLTextureUsageShaderRead);
        [texture replaceRegion:MTLRegionMake2D(0, 0, desc->w, desc->h)
                   mipmapLevel:0
                     withBytes:pixels
                   bytesPerRow:(NSUInteger)desc->w * 4u];
        return bh_mac_register_owned(texture, desc->w, desc->h, (desc->flags & BH_MAC_FRAME_PREMULTIPLIED) != 0u);
    }
}

uint64_t bh_gfx_target(const BhTargetDesc *desc) {
    @autoreleasepool {
        if (desc == NULL || !bh_mac_gfx_start()) {
            bh_common_set_error("invalid target descriptor");
            return 0u;
        }
        if (desc->kind == BH_TARGET_ENCODER) {
            return bh_mac_lookup(desc->owner, BhMacVideoEncoder.class) != nil ? desc->owner : 0u;
        }
        if (desc->kind == BH_TARGET_PREVIEW) {
            return bh_mac_lookup(desc->owner, BhMacPreview.class) != nil ? desc->owner : 0u;
        }
        if (desc->kind == BH_TARGET_VCAM) {
            return bh_mac_lookup(desc->owner, BhMacVirtualCam.class) != nil ? desc->owner : 0u;
        }
        if ((desc->kind != BH_TARGET_CANVAS && desc->kind != BH_TARGET_SCRATCH) || desc->w == 0u || desc->h == 0u
            || desc->w > 16384u || desc->h > 16384u) {
            bh_common_set_error("unsupported target kind or size");
            return 0u;
        }
        id<MTLTexture> texture = bh_mac_new_color_texture(desc->w, desc->h, MTLPixelFormatBGRA8Unorm,
                                                          MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
        return bh_mac_register_owned(texture, desc->w, desc->h, desc->kind == BH_TARGET_CANVAS);
    }
}

void bh_gfx_release(uint64_t object) {
    @autoreleasepool {
        if (bh_mac_claim(object, BhMacTexture.class) == nil) {
            bh_mac_claim(object, BhMacEffect.class);
        }
    }
}

static BhMacTexture *bh_mac_hold_texture(uint64_t handle, NSMutableArray *held) {
    BhMacTexture *texture = bh_mac_lookup(handle, BhMacTexture.class);
    if (texture != nil) {
        [held addObject:texture];
        BhMacFrame *frame = bh_mac_texture_retain_frame(texture);
        if (frame != nil) {
            [held addObject:frame];
        }
    }
    return texture;
}

static bool bh_mac_apply_scissor(id<MTLRenderCommandEncoder> render, const uint32_t scissor[4], NSUInteger width, NSUInteger height) {
    MTLScissorRect rect = {0, 0, width, height};
    if (scissor[2] != 0u || scissor[3] != 0u) {
        rect.x = MIN((NSUInteger)scissor[0], width);
        rect.y = MIN((NSUInteger)scissor[1], height);
        rect.width = MIN((NSUInteger)scissor[2], width - rect.x);
        rect.height = MIN((NSUInteger)scissor[3], height - rect.y);
    }
    if (rect.width == 0u || rect.height == 0u) {
        return false;
    }
    [render setScissorRect:rect];
    return true;
}

static BhMacTexture *bh_mac_take_sized(NSMutableArray<BhMacTexture *> *textures, uint32_t width, uint32_t height) {
    for (NSUInteger index = 0; index < textures.count; ++index) {
        BhMacTexture *texture = textures[index];
        if (texture->width == width && texture->height == height) {
            [textures removeObjectAtIndex:index];
            return texture;
        }
    }
    return nil;
}

static NSMutableArray<BhMacTexture *> *bh_mac_replace_scratch(NSMutableArray<BhMacTexture *> *textures) {
    os_unfair_lock_lock(&g_scratch_lock);
    NSMutableArray<BhMacTexture *> *replaced = g_scratch;
    g_scratch = textures;
    os_unfair_lock_unlock(&g_scratch_lock);
    return replaced;
}

@interface BhMacScratchFrame : NSObject {
@public
    NSMutableArray<BhMacTexture *> *idle;
    NSMutableArray<BhMacTexture *> *leased;
}
- (BhMacTexture *)leaseWidth:(uint32_t)width height:(uint32_t)height;
- (void)recycle:(BhMacTexture *)texture;
- (void)recycleAll;
- (void)keepOnlyUsed;
@end

@implementation BhMacScratchFrame
- (instancetype)init {
    self = [super init];
    if (self != nil) {
        idle = [NSMutableArray array];
        leased = [NSMutableArray array];
    }
    return self;
}

- (BhMacTexture *)leaseWidth:(uint32_t)width height:(uint32_t)height {
    BhMacTexture *texture = bh_mac_take_sized(idle, width, height);
    if (texture == nil) {
        os_unfair_lock_lock(&g_scratch_lock);
        texture = bh_mac_take_sized(g_scratch, width, height);
        os_unfair_lock_unlock(&g_scratch_lock);
    }
    if (texture == nil) {
        id<MTLTexture> primary = bh_mac_new_color_texture(width, height, MTLPixelFormatBGRA8Unorm,
                                                          MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
        texture = bh_mac_owned_texture(primary, width, height, NO);
    }
    if (texture != nil) {
        texture->logicalWidth = 0u;
        texture->logicalHeight = 0u;
        [leased addObject:texture];
    } else {
        atomic_fetch_add_explicit(&g_lost_frames, 1u, memory_order_relaxed);
    }
    return texture;
}

- (void)recycle:(BhMacTexture *)texture {
    [leased removeObjectIdenticalTo:texture];
    [idle addObject:texture];
}

- (void)recycleAll {
    [idle addObjectsFromArray:leased];
    [leased removeAllObjects];
}

- (void)keepOnlyUsed {
    [self recycleAll];
    bh_mac_replace_scratch(idle);
}
@end

static NSString *bh_mac_shared_pool_key(uint32_t width, uint32_t height, BOOL fullRange) {
    return [NSString stringWithFormat:@"%ux%u:%u", width, height, fullRange ? 1u : 0u];
}

static CVPixelBufferPoolRef bh_mac_copy_shared_pool(uint32_t width, uint32_t height, BOOL fullRange) CF_RETURNS_RETAINED {
    NSString *key = bh_mac_shared_pool_key(width, height, fullRange);
    os_unfair_lock_lock(&g_shared_pool_lock);
    if (g_shared_pools == nil) {
        g_shared_pools = [NSMutableDictionary dictionary];
    }
    NSValue *stored = g_shared_pools[key];
    CVPixelBufferPoolRef pool = stored != nil ? (CVPixelBufferPoolRef)stored.pointerValue : NULL;
    if (pool == NULL) {
        NSDictionary *attributes = @{
            (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey:
                @(fullRange ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                            : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
            (__bridge NSString *)kCVPixelBufferWidthKey: @(width),
            (__bridge NSString *)kCVPixelBufferHeightKey: @(height),
            (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
            (__bridge NSString *)kCVPixelBufferMetalCompatibilityKey: @YES
        };
        if (CVPixelBufferPoolCreate(kCFAllocatorDefault, NULL, (__bridge CFDictionaryRef)attributes, &pool) != kCVReturnSuccess) {
            pool = NULL;
        } else {
            g_shared_pools[key] = [NSValue valueWithPointer:pool];
        }
    }
    if (pool != NULL) {
        CFRetain(pool);
    }
    os_unfair_lock_unlock(&g_shared_pool_lock);
    return pool;
}

static void bh_mac_release_shared_pool_dict(NSMutableDictionary<NSString *, NSValue *> *pools) {
    for (NSValue *stored in pools.allValues) {
        CVPixelBufferPoolRef pool = (CVPixelBufferPoolRef)stored.pointerValue;
        if (pool != NULL) {
            CFRelease(pool);
        }
    }
}

static void bh_mac_shared_pool_flush(uint32_t width, uint32_t height, BOOL fullRange) {
    NSString *key = bh_mac_shared_pool_key(width, height, fullRange);
    CVPixelBufferPoolRef pool = NULL;
    os_unfair_lock_lock(&g_shared_pool_lock);
    NSValue *stored = g_shared_pools[key];
    if (stored != nil) {
        pool = (CVPixelBufferPoolRef)stored.pointerValue;
        if (pool != NULL) {
            CFRetain(pool);
        }
    }
    os_unfair_lock_unlock(&g_shared_pool_lock);
    if (pool != NULL) {
        CVPixelBufferPoolFlush(pool, kCVPixelBufferPoolFlushExcessBuffers);
        CFRelease(pool);
    }
}

void bh_mac_shared_pools_prune(void) {
    NSArray *encoders = bh_mac_objects(BhMacVideoEncoder.class);
    NSMutableDictionary<NSString *, NSNumber *> *counts = [NSMutableDictionary dictionary];
    for (BhMacVideoEncoder *video in encoders) {
        NSString *key = bh_mac_shared_pool_key(video->width, video->height, video->fullRange);
        counts[key] = @(counts[key].unsignedIntegerValue + 1u);
    }
    NSMutableDictionary<NSString *, NSValue *> *removed = [NSMutableDictionary dictionary];
    os_unfair_lock_lock(&g_shared_pool_lock);
    for (NSString *key in g_shared_pools.allKeys) {
        if (counts[key].unsignedIntegerValue < 2u) {
            removed[key] = g_shared_pools[key];
            [g_shared_pools removeObjectForKey:key];
        }
    }
    os_unfair_lock_unlock(&g_shared_pool_lock);
    bh_mac_release_shared_pool_dict(removed);
}

void bh_mac_gfx_release_scratch(void) {
    bh_mac_replace_scratch(nil);
    NSMutableDictionary<NSString *, NSValue *> *removed = nil;
    os_unfair_lock_lock(&g_shared_pool_lock);
    removed = g_shared_pools;
    g_shared_pools = nil;
    os_unfair_lock_unlock(&g_shared_pool_lock);
    if (removed != nil) {
        bh_mac_release_shared_pool_dict(removed);
    }
}

static id<MTLRenderCommandEncoder> bh_mac_overwrite_encoder(id<MTLCommandBuffer> commands, id<MTLTexture> target) {
    MTLRenderPassDescriptor *descriptor = [MTLRenderPassDescriptor renderPassDescriptor];
    descriptor.colorAttachments[0].texture = target;
    descriptor.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    descriptor.colorAttachments[0].storeAction = MTLStoreActionStore;
    return [commands renderCommandEncoderWithDescriptor:descriptor];
}

static uint32_t bh_mac_logical_width(BhMacTexture *texture) {
    return texture->logicalWidth != 0u ? texture->logicalWidth : texture->width;
}

static uint32_t bh_mac_logical_height(BhMacTexture *texture) {
    return texture->logicalHeight != 0u ? texture->logicalHeight : texture->height;
}

static BhMacTexture *bh_mac_straighten(BhMacFrameWork *work, BhMacTexture *source) {
    BhMacTexture *output = [work->scratch leaseWidth:source->width height:source->height];
    if (output == nil) {
        return nil;
    }
    output->logicalWidth = source->logicalWidth;
    output->logicalHeight = source->logicalHeight;
    BhMacItemUniforms uniforms = {
        .linear = {1.0f, 0.0f, 0.0f, 1.0f},
        .source_size = {(float)source->width, (float)source->height},
        .uv = {0.0f, 0.0f, 1.0f, 1.0f},
        .target_size = {(float)source->width, (float)source->height},
        .opacity = 1.0f,
        .premultiplied = source->premultiplied ? 1u : 0u,
        .flipped = source->flippedVertically ? 1u : 0u
    };
    id<MTLRenderCommandEncoder> render = bh_mac_overwrite_encoder(work->commands, output->primary);
    [render setRenderPipelineState:source->chroma != nil ? g_straight_nv12_pipeline : g_straight_rgba_pipeline];
    [render setFragmentTexture:source->primary atIndex:0];
    if (source->chroma != nil) {
        [render setFragmentTexture:source->chroma atIndex:1];
    }
    [render setFragmentSamplerState:source->chroma != nil ? g_linear_sampler : g_point_sampler atIndex:0];
    [render setVertexBytes:&uniforms length:sizeof(uniforms) atIndex:0];
    [render setFragmentBytes:&uniforms length:sizeof(uniforms) atIndex:0];
    [render drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
    [render endEncoding];
    return output;
}

@interface BhMacEffectDraw : NSObject {
@public
    BhMacEffect *effect;
    BhMacTexture *source;
    BhMacTexture *input;
    BhMacTexture *aux;
    const BhDrawItem *item;
}
@end

@implementation BhMacEffectDraw
@end

static BhMacEffectDraw *bh_mac_resolve_effect(BhMacFrameWork *work, const BhDrawItem *item) {
    BhMacEffect *effect = item->effect > BH_EFFECT_SOLID ? bh_mac_lookup(item->effect, BhMacEffect.class) : nil;
    if (effect == nil) {
        return nil;
    }
    BhMacEffectDraw *draw = [[BhMacEffectDraw alloc] init];
    draw->effect = effect;
    draw->item = item;
    draw->source = bh_mac_hold_texture(item->texture, work->held);
    draw->aux = effect->needsAux ? bh_mac_hold_texture(item->aux_texture, work->held) : nil;
    bool uniforms_fit = item->uniform_len >= effect->uniformBytes && item->uniform_len <= BH_MAC_INLINE_UNIFORM_LIMIT
        && (uint64_t)item->uniform_off + item->uniform_len <= work->uniforms.length;
    bool aux_fits = !effect->needsAux || (draw->aux != nil && draw->aux->primary.textureType == MTLTextureType2D);
    return draw->source != nil && uniforms_fit && aux_fits ? draw : nil;
}

static BhMacTexture *bh_mac_straight_input(BhMacFrameWork *work, BhMacTexture *source) {
    bool straight = source->chroma == nil && !source->premultiplied && !source->flippedVertically;
    return straight ? source : bh_mac_straighten(work, source);
}

static void bh_mac_encode_effect(
    BhMacFrameWork *work,
    id<MTLRenderCommandEncoder> render,
    id<MTLRenderPipelineState> pipeline,
    BhMacEffectDraw *draw,
    BhMacTexture *input
) {
    const BhDrawItem *item = draw->item;
    BhMacEffectFrame frame = {.resolution = {(float)input->width, (float)input->height}, .dpr = 1.0f};
    [render setRenderPipelineState:pipeline];
    [render setFragmentBytes:&frame length:sizeof(frame) atIndex:0];
    if (item->uniform_len > 0u) {
        [render setFragmentBytes:work->uniforms.bytes + item->uniform_off length:item->uniform_len atIndex:1];
    }
    [render setFragmentTexture:input->primary atIndex:0];
    if (draw->aux != nil) {
        [render setFragmentTexture:draw->aux->primary atIndex:1];
    }
    [render drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
}

static id bh_mac_run_effect(BhMacFrameWork *work, const BhDrawItem *item) {
    if (item->effect <= BH_EFFECT_SOLID) {
        return nil;
    }
    BhMacEffectDraw *draw = bh_mac_resolve_effect(work, item);
    BhMacTexture *input = draw != nil ? bh_mac_straight_input(work, draw->source) : nil;
    BhMacTexture *output = input != nil ? [work->scratch leaseWidth:input->width height:input->height] : nil;
    if (output == nil) {
        return NSNull.null;
    }
    output->logicalWidth = input->logicalWidth;
    output->logicalHeight = input->logicalHeight;
    id<MTLRenderCommandEncoder> render = bh_mac_overwrite_encoder(work->commands, output->primary);
    bh_mac_encode_effect(work, render, draw->effect->pipeline, draw, input);
    [render endEncoding];
    if (input != draw->source) {
        [work->scratch recycle:input];
    }
    [work->held addObject:output];
    return output;
}

static bool bh_mac_covers_target(const BhDrawItem *item, BhMacTexture *texture, uint32_t width, uint32_t height) {
    bool unclipped = (item->scissor[2] == 0u && item->scissor[3] == 0u)
        || (item->scissor[0] == 0u && item->scissor[1] == 0u && item->scissor[2] >= width && item->scissor[3] >= height);
    return item->blend == 0u && item->opacity == 1.0f && unclipped
        && item->uv[0] == 0.0f && item->uv[1] == 0.0f && item->uv[2] == 1.0f && item->uv[3] == 1.0f
        && item->xform[1] == 0.0f && item->xform[2] == 0.0f && item->xform[4] == 0.0f && item->xform[5] == 0.0f
        && fabsf(item->xform[0] * (float)bh_mac_logical_width(texture) - (float)width) < 0.5f
        && fabsf(item->xform[3] * (float)bh_mac_logical_height(texture) - (float)height) < 0.5f;
}

static BhMacEffectDraw *bh_mac_direct_effect(BhMacFrameWork *work, id<MTLTexture> target, const BhDrawItem *item) {
    BhMacEffectDraw *draw = bh_mac_resolve_effect(work, item);
    if (draw == nil) {
        return nil;
    }
    bool unscaled = bh_mac_logical_width(draw->source) == draw->source->width
        && bh_mac_logical_height(draw->source) == draw->source->height;
    bool direct = unscaled && draw->source->width == target.width && draw->source->height == target.height
        && item->xform[0] == 1.0f && item->xform[3] == 1.0f
        && bh_mac_covers_target(item, draw->source, draw->source->width, draw->source->height)
        && draw->source->primary != target && (draw->aux == nil || draw->aux->primary != target);
    draw->input = direct ? bh_mac_straight_input(work, draw->source) : nil;
    if (draw->input == nil) {
        return nil;
    }
    if (draw->input != draw->source) {
        [work->held addObject:draw->input];
    }
    return draw;
}

static void bh_mac_draw_item(
    BhMacFrameWork *work,
    id<MTLRenderCommandEncoder> render,
    id<MTLTexture> target,
    const BhDrawItem *item,
    BhMacTexture *filtered,
    bool keeps_straight
) {
    const BhMacUniformBytes uniform_bytes = work->uniforms;
    bool solid = item->effect == BH_EFFECT_SOLID
        && (uint64_t)item->uniform_off + BH_MAC_SOLID_UNIFORM_BYTES <= uniform_bytes.length;
    BhMacTexture *texture = solid ? nil : (filtered ?: bh_mac_hold_texture(item->texture, work->held));
    if ((!solid && texture == nil) || !bh_mac_apply_scissor(render, item->scissor, target.width, target.height)) {
        return;
    }
    float source_width = solid ? (float)target.width : (float)bh_mac_logical_width(texture);
    float source_height = solid ? (float)target.height : (float)bh_mac_logical_height(texture);
    BhMacItemUniforms uniforms = {
        .linear = {item->xform[0], item->xform[1], item->xform[2], item->xform[3]},
        .translate = {item->xform[4], item->xform[5]},
        .source_size = {source_width * (item->uv[2] - item->uv[0]), source_height * (item->uv[3] - item->uv[1])},
        .uv = {item->uv[0], item->uv[1], item->uv[2], item->uv[3]},
        .target_size = {(float)target.width, (float)target.height},
        .opacity = item->opacity,
        .premultiplied = keeps_straight || (!solid && texture->premultiplied) ? 1u : 0u
    };
    uint32_t mode = item->blend < BH_MAC_BLEND_MODES ? item->blend : 0u;
    if (solid) {
        for (uint32_t channel = 0; channel < BH_MAC_SOLID_UNIFORM_BYTES; ++channel) {
            uniforms.color[channel] = (float)uniform_bytes.bytes[item->uniform_off + channel] / 255.0f;
        }
        [render setRenderPipelineState:g_solid_pipelines[mode]];
    } else {
        uniforms.flipped = texture->flippedVertically ? 1u : 0u;
        [render setRenderPipelineState:texture->chroma != nil ? g_nv12_pipelines[mode] : g_rgba_pipelines[mode]];
        [render setFragmentTexture:texture->primary atIndex:0];
        if (texture->chroma != nil) {
            [render setFragmentTexture:texture->chroma atIndex:1];
        }
        [render setFragmentSamplerState:item->sampler == BH_MAC_SAMPLER_POINT ? g_point_sampler : g_linear_sampler atIndex:0];
    }
    [render setVertexBytes:&uniforms length:sizeof(uniforms) atIndex:0];
    [render setFragmentBytes:&uniforms length:sizeof(uniforms) atIndex:0];
    [render drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
}

static void bh_mac_render_pass(BhMacFrameWork *work, id<MTLTexture> target, const BhTargetPass *pass, bool keeps_straight) {
    [work->scratch recycleAll];
    NSMutableDictionary<NSNumber *, id> *filtered = nil;
    for (uint32_t offset = 0; offset < pass->item_count; ++offset) {
        const BhDrawItem *item = &work->items[pass->first_item + offset];
        id result = bh_mac_direct_effect(work, target, item) ?: bh_mac_run_effect(work, item);
        if (result != nil) {
            filtered = filtered ?: [NSMutableDictionary dictionary];
            filtered[@(offset)] = result;
        }
    }
    MTLRenderPassDescriptor *descriptor = [MTLRenderPassDescriptor renderPassDescriptor];
    descriptor.colorAttachments[0].texture = target;
    descriptor.colorAttachments[0].loadAction = pass->load == BH_MAC_LOAD_CLEAR ? MTLLoadActionClear : MTLLoadActionLoad;
    descriptor.colorAttachments[0].storeAction = MTLStoreActionStore;
    descriptor.colorAttachments[0].clearColor =
        MTLClearColorMake(pass->clear[0], pass->clear[1], pass->clear[2], pass->clear[3]);
    id<MTLRenderCommandEncoder> render = [work->commands renderCommandEncoderWithDescriptor:descriptor];
    for (uint32_t offset = 0; offset < pass->item_count; ++offset) {
        const BhDrawItem *item = &work->items[pass->first_item + offset];
        id result = filtered[@(offset)];
        if ([result isKindOfClass:BhMacEffectDraw.class]) {
            BhMacEffectDraw *direct = result;
            if (bh_mac_apply_scissor(render, item->scissor, target.width, target.height)) {
                bh_mac_encode_effect(work, render, keeps_straight ? direct->effect->pipeline : direct->effect->compositePipeline, direct, direct->input);
            }
        } else if (result != NSNull.null) {
            bh_mac_draw_item(work, render, target, item, result, keeps_straight);
        }
    }
    [render endEncoding];
}

static BhMacTexture *bh_mac_passthrough_source(BhMacFrameWork *work, const BhMacVideoEncoder *encoder, const BhTargetPass *pass) {
    if (pass->item_count != 1u) {
        return nil;
    }
    const BhDrawItem *item = &work->items[pass->first_item];
    if (item->effect != BH_EFFECT_DEFAULT && item->effect != BH_EFFECT_TEXTURE) {
        return nil;
    }
    BhMacTexture *texture = bh_mac_hold_texture(item->texture, work->held);
    bool readable = texture != nil && texture->chroma == nil && texture->premultiplied;
    bool unscaled = texture != nil && bh_mac_logical_width(texture) == texture->width
        && bh_mac_logical_height(texture) == texture->height;
    return readable && unscaled && bh_mac_covers_target(item, texture, encoder->width, encoder->height) ? texture : nil;
}

static id<MTLTexture> bh_mac_cached_plane(CVPixelBufferRef buffer, MTLPixelFormat format, size_t plane) {
    NSDictionary *attributes = @{
        (__bridge NSString *)kCVMetalTextureUsage: @(MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite)
    };
    CVMetalTextureRef wrapper = NULL;
    if (CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, g_texture_cache, buffer, (__bridge CFDictionaryRef)attributes, format,
            CVPixelBufferGetWidthOfPlane(buffer, plane), CVPixelBufferGetHeightOfPlane(buffer, plane), plane,
            &wrapper) != kCVReturnSuccess) {
        return nil;
    }
    id<MTLTexture> texture = CVMetalTextureGetTexture(wrapper);
    CFRelease(wrapper);
    CVMetalTextureCacheFlush(g_texture_cache, 0);
    return texture;
}

static void bh_mac_touch_plane(BhMacVideoEncoder *encoder, CVPixelBufferRef buffer, uint64_t now) {
    NSNumber *key = @(IOSurfaceGetID(CVPixelBufferGetIOSurface(buffer)));
    BhMacPlanes *planes = encoder->planesBySurface[key];
    if (planes != nil) {
        planes->usedNs = now;
    }
}

static void bh_mac_forget_unused_planes(BhMacVideoEncoder *encoder, uint64_t now) {
    if (now - encoder->planesSweptNs < BH_MAC_NS_PER_SECOND) {
        return;
    }
    NSUInteger known = encoder->planesBySurface.count;
    @autoreleasepool {
        for (NSNumber *key in encoder->planesBySurface.allKeys) {
            if (encoder->planesBySurface[key]->usedNs < encoder->planesSweptNs) {
                [encoder->planesBySurface removeObjectForKey:key];
            }
        }
    }
    if (known - encoder->planesBySurface.count > BH_MAC_MOST_IDLE_ENCODE_BUFFERS) {
        encoder->spareFlushSweeps = 2u;
        CVMetalTextureCacheFlush(g_texture_cache, 0);
        [encoder releaseSpareBuffers];
        bh_mac_shared_pool_flush(encoder->width, encoder->height, encoder->fullRange);
    } else if (encoder->spareFlushSweeps > 0u) {
        encoder->spareFlushSweeps -= 1u;
        CVMetalTextureCacheFlush(g_texture_cache, 0);
        [encoder releaseSpareBuffers];
        bh_mac_shared_pool_flush(encoder->width, encoder->height, encoder->fullRange);
    }
    encoder->planesSweptNs = now;
}

static BhMacPlanes *bh_mac_encoder_planes(BhMacVideoEncoder *encoder, CVPixelBufferRef buffer) {
    uint64_t now = bh_now_ns();
    bh_mac_forget_unused_planes(encoder, now);
    NSNumber *key = @(IOSurfaceGetID(CVPixelBufferGetIOSurface(buffer)));
    BhMacPlanes *planes = encoder->planesBySurface[key];
    if (planes != nil) {
        planes->usedNs = now;
        return planes;
    }
    planes = [[BhMacPlanes alloc] init];
    planes->luma = bh_mac_cached_plane(buffer, MTLPixelFormatR8Unorm, 0u);
    planes->chroma = bh_mac_cached_plane(buffer, MTLPixelFormatRG8Unorm, 1u);
    if (planes->luma == nil || planes->chroma == nil) {
        return nil;
    }
    planes->usedNs = now;
    encoder->planesBySurface[key] = planes;
    return planes;
}

static BhMacEncodeJob *bh_mac_converted_job(
    BhMacFrameWork *work,
    BhMacTexture *source,
    const BhMacVideoEncoder *encoder,
    uint32_t convert
) {
    for (BhMacEncodeJob *job in work->jobs) {
        if (job->fromSharedPool && job->convertedSource == source && job->convert == convert
            && job->encoder->width == encoder->width && job->encoder->height == encoder->height
            && job->encoder->fullRange == encoder->fullRange) {
            return job;
        }
    }
    return nil;
}

static uint64_t bh_mac_shared_pool_limit(
    BhMacFrameWork *work,
    size_t passIndex,
    BhMacVideoEncoder *encoder,
    BhMacTexture *direct,
    uint32_t convert
) {
    if (direct == nil || work->passes == NULL) {
        return 0u;
    }
    uint64_t limit = 0u;
    for (size_t other = passIndex + 1u; other < work->passCount; ++other) {
        const BhTargetPass *otherPass = &work->passes[other];
        if (otherPass->convert != convert) {
            continue;
        }
        BhMacVideoEncoder *twin = bh_mac_lookup(otherPass->target, BhMacVideoEncoder.class);
        if (twin == nil || twin == encoder || twin->width != encoder->width
            || twin->height != encoder->height || twin->fullRange != encoder->fullRange) {
            continue;
        }
        if (bh_mac_passthrough_source(work, twin, otherPass) == direct) {
            uint64_t twinLimit = [twin mostBuffers];
            uint64_t pairLimit = MIN([encoder mostBuffers], twinLimit);
            limit = limit == 0u ? pairLimit : MIN(limit, pairLimit);
        }
    }
    return limit;
}

static void bh_mac_forget_conversions(BhMacFrameWork *work, BhMacTexture *rewritten) {
    for (BhMacEncodeJob *job in work->jobs) {
        if (job->convertedSource == rewritten) {
            job->convertedSource = nil;
        }
    }
}

static bool bh_mac_matches_converted(
    const BhMacConvertedFrame *cached,
    BhMacTexture *direct,
    const BhDrawItem *item,
    const BhMacVideoEncoder *encoder,
    const BhTargetPass *pass
) {
    if (cached == nil || atomic_load_explicit(&cached->state, memory_order_acquire) == BH_MAC_CONVERT_FAILED) {
        return false;
    }
    uint64_t version = atomic_load_explicit(&direct->contentVersion, memory_order_acquire);
    uint64_t sequence = bh_mac_texture_frame_sequence(direct);
    return cached->source == direct && cached->sourceHandle == item->texture && cached->sourceVersion == version
        && cached->backingSequence == sequence && cached->width == encoder->width && cached->height == encoder->height
        && cached->convert == pass->convert && cached->pixelFormat == (uint32_t)direct->primary.pixelFormat
        && cached->sampler == item->sampler && cached->itemFlags == item->flags
        && cached->scaleX == item->xform[0] && cached->scaleY == item->xform[3]
        && cached->fullRange == encoder->fullRange && cached->premultiplied == direct->premultiplied
        && cached->flipped == direct->flippedVertically;
}

static BhMacConvertedFrame *bh_mac_make_converted_frame(
    CVPixelBufferRef buffer,
    BhMacTexture *direct,
    const BhDrawItem *item,
    const BhMacVideoEncoder *encoder,
    const BhTargetPass *pass
) {
    BhMacConvertedFrame *frame = [[BhMacConvertedFrame alloc] init];
    frame->pixelBuffer = CVPixelBufferRetain(buffer);
    frame->source = direct;
    frame->sourceHandle = item->texture;
    frame->sourceVersion = atomic_load_explicit(&direct->contentVersion, memory_order_acquire);
    frame->backingSequence = bh_mac_texture_frame_sequence(direct);
    frame->width = encoder->width;
    frame->height = encoder->height;
    frame->convert = pass->convert;
    frame->pixelFormat = (uint32_t)direct->primary.pixelFormat;
    frame->sampler = item->sampler;
    frame->itemFlags = item->flags;
    frame->scaleX = item->xform[0];
    frame->scaleY = item->xform[3];
    frame->fullRange = encoder->fullRange;
    frame->premultiplied = direct->premultiplied;
    frame->flipped = direct->flippedVertically;
    frame->ready = dispatch_group_create();
    dispatch_group_enter(frame->ready);
    return frame;
}

static BhMacEncodeJob *bh_mac_encode_pass(BhMacFrameWork *work, BhMacVideoEncoder *encoder, const BhTargetPass *pass, size_t passIndex) {
    if (work->commands == nil) {
        return nil;
    }
    BhMacTexture *direct = bh_mac_passthrough_source(work, encoder, pass);
    const BhDrawItem *item = direct != nil ? &work->items[pass->first_item] : NULL;
    BhMacEncodeJob *converted = direct != nil ? bh_mac_converted_job(work, direct, encoder, pass->convert) : nil;
    BhMacConvertedFrame *reused = nil;
    if (converted == nil && direct != nil) {
        BhMacConvertedFrame *candidate = [encoder copyLastConverted];
        if (bh_mac_matches_converted(candidate, direct, item, encoder, pass)) {
            reused = candidate;
        }
    }
    BOOL fromSharedPool = NO;
    CVPixelBufferRef buffer = NULL;
    if (converted != nil) {
        buffer = [encoder joinGpuEncode:converted->pixelBuffer];
        fromSharedPool = buffer != NULL;
    } else if (reused != nil) {
        buffer = [encoder joinGpuEncode:reused->pixelBuffer];
    } else {
        uint64_t sharedLimit = bh_mac_shared_pool_limit(work, passIndex, encoder, direct, pass->convert);
        if (sharedLimit > 0u) {
            CVPixelBufferPoolRef sharedPool = bh_mac_copy_shared_pool(encoder->width, encoder->height, encoder->fullRange);
            if (sharedPool != NULL) {
                buffer = [encoder beginSharedEncodeFromPool:sharedPool limit:sharedLimit];
                CFRelease(sharedPool);
                fromSharedPool = buffer != NULL;
            }
        }
        if (buffer == NULL) {
            buffer = [encoder beginGpuEncode];
        }
    }
    if (buffer == NULL) {
        return nil;
    }
    BhMacEncodeJob *job = [[BhMacEncodeJob alloc] init];
    job->encoder = encoder;
    job->pixelBuffer = buffer;
    job->ptsNs = pass->pts_ns;
    job->convert = pass->convert;
    job->fromSharedPool = fromSharedPool;
    job->keyframe = (pass->flags & BH_PASS_KEYFRAME) != 0u;
    if (converted != nil) {
        uint64_t now = bh_now_ns();
        bh_mac_touch_plane(encoder, buffer, now);
        bh_mac_forget_unused_planes(encoder, now);
        job->convertedSource = direct;
        job->convertedFrame = converted->convertedFrame;
        job->reusedConverted = converted->convertedFrame != nil;
        return job;
    }
    if (reused != nil) {
        uint64_t now = bh_now_ns();
        bh_mac_touch_plane(encoder, buffer, now);
        bh_mac_forget_unused_planes(encoder, now);
        job->convertedSource = direct;
        job->convertedFrame = reused;
        job->reusedConverted = YES;
        return job;
    }
    BhMacPlanes *planes = bh_mac_encoder_planes(encoder, buffer);
    if (planes == nil) {
        [encoder leaveGpuEncode];
        return nil;
    }
    [work->held addObject:planes];
    job->convertedSource = direct;

    id<MTLTexture> source = direct != nil ? direct->primary : nil;
    if (source == nil) {
        [encoder setLastConverted:nil];
        if (encoder->composite == nil) {
            id<MTLTexture> primary = bh_mac_new_color_texture(encoder->width, encoder->height, MTLPixelFormatBGRA8Unorm,
                                                              MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
            encoder->composite = bh_mac_owned_texture(primary, encoder->width, encoder->height, YES);
        }
        source = encoder->composite->primary;
        bh_mac_render_pass(work, source, pass, false);
    }

    BhMacConvertUniforms convert = {
        .full_range = encoder->fullRange ? 1u : 0u,
        .flipped = direct != nil && direct->flippedVertically ? 1u : 0u
    };
    id<MTLComputeCommandEncoder> compute = [work->commands computeCommandEncoder];
    [compute setComputePipelineState:g_convert_pipeline];
    [compute setTexture:source atIndex:0];
    [compute setTexture:planes->luma atIndex:1];
    [compute setTexture:planes->chroma atIndex:2];
    [compute setBytes:&convert length:sizeof(convert) atIndex:0];
    MTLSize grid = MTLSizeMake(encoder->width / 2u, encoder->height / 2u, 1);
    NSUInteger lane = g_convert_pipeline.threadExecutionWidth;
    MTLSize group = MTLSizeMake(lane, g_convert_pipeline.maxTotalThreadsPerThreadgroup / lane, 1);
    [compute dispatchThreads:grid threadsPerThreadgroup:group];
    [compute endEncoding];
    if (direct != nil) {
        BhMacConvertedFrame *fresh = bh_mac_make_converted_frame(buffer, direct, item, encoder, pass);
        job->convertedFrame = fresh;
        [encoder setLastConverted:fresh];
    }
    return job;
}

@interface BhMacTexelProbe : NSObject {
@public
    uint64_t target;
    id<MTLBuffer> staging;
}
@end

@implementation BhMacTexelProbe
@end

static BhMacTexelProbe *bh_mac_schedule_texel_probe(id<MTLCommandBuffer> commands, BhMacTexture *target, const BhTargetPass *pass) {
    uint32_t x = pass->reserved & 0xffffu;
    uint32_t y = pass->reserved >> 16;
    id<MTLBuffer> staging = x < target->width && y < target->height
        ? [g_device newBufferWithLength:sizeof(uint32_t) options:MTLResourceStorageModeShared]
        : nil;
    if (staging == nil) {
        return nil;
    }
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    [blit copyFromTexture:target->primary
                 sourceSlice:0
                 sourceLevel:0
                sourceOrigin:MTLOriginMake(x, y, 0)
                  sourceSize:MTLSizeMake(1, 1, 1)
                    toBuffer:staging
           destinationOffset:0
      destinationBytesPerRow:sizeof(uint32_t)
    destinationBytesPerImage:sizeof(uint32_t)];
    [blit endEncoding];
    BhMacTexelProbe *probe = [[BhMacTexelProbe alloc] init];
    probe->target = pass->target;
    probe->staging = staging;
    return probe;
}

static void bh_mac_report_texels(BhMacFrameWork *work) {
    if (work->probes.count == 0u) {
        return;
    }
    [work->commands waitUntilCompleted];
    if (work->commands.status != MTLCommandBufferStatusCompleted) {
        return;
    }
    for (BhMacTexelProbe *probe in work->probes) {
        uint32_t bgra = 0u;
        memcpy(&bgra, probe->staging.contents, sizeof(bgra));
        uint32_t rgba = (bgra & 0xff00ff00u) | ((bgra >> 16) & 0xffu) | ((bgra & 0xffu) << 16);
        bh_mac_count_readback(sizeof(bgra));
        bh_mac_push_event(BH_EV_TEXEL_PROBE, 0u, probe->target, rgba, 0u);
    }
}

static bool bh_mac_pass_in_range(const BhTargetPass *pass, size_t n_items) {
    return (uint64_t)pass->first_item + pass->item_count <= n_items;
}

static void bh_mac_record_gpu_time(uint64_t nanoseconds) {
    os_unfair_lock_lock(&g_timing_lock);
    g_gpu_samples[g_gpu_sample_count % BH_MAC_TIMING_SAMPLES] = nanoseconds;
    g_gpu_sample_count += 1u;
    os_unfair_lock_unlock(&g_timing_lock);
}

@interface BhMacPreviewFrame : NSObject {
@public
    BhMacPreview *preview;
    id<CAMetalDrawable> drawable;
}
@end

@implementation BhMacPreviewFrame
@end

static BhMacPreviewFrame *bh_mac_preview_frame(BhMacPreview *preview, NSMutableArray<BhMacPreviewFrame *> *frames) {
    for (BhMacPreviewFrame *frame in frames) {
        if (frame->preview == preview) {
            return frame;
        }
    }
    BhMacPreviewFrame *frame = [[BhMacPreviewFrame alloc] init];
    frame->preview = preview;
    frame->drawable = [preview->layer nextDrawable];
    if (frame->drawable == nil) {
        atomic_fetch_add_explicit(&g_skipped, 1u, memory_order_relaxed);
        atomic_fetch_add_explicit(&g_lost_frames, 1u, memory_order_relaxed);
    }
    [frames addObject:frame];
    return frame;
}

static void bh_mac_present_frames(id<MTLCommandBuffer> commands, NSArray<BhMacPreviewFrame *> *frames) {
    for (BhMacPreviewFrame *frame in frames) {
        if (frame->drawable != nil) {
            [commands presentDrawable:frame->drawable];
        }
    }
}

@interface BhMacCameraFrame : NSObject {
@public
    BhMacVirtualCam *camera;
    id<MTLTexture> texture;
    uint32_t buffer;
    uint64_t ticket;
    uint64_t ptsNs;
}
@end

@implementation BhMacCameraFrame
@end

static BhMacCameraFrame *bh_mac_camera_frame(BhMacVirtualCam *camera, NSMutableArray<BhMacCameraFrame *> *frames) {
    for (BhMacCameraFrame *frame in frames) {
        if (frame->camera == camera) {
            return frame;
        }
    }
    BhMacCameraFrame *frame = [[BhMacCameraFrame alloc] init];
    frame->camera = camera;
    frame->texture = [camera acquireBackTexture:&frame->buffer ticket:&frame->ticket];
    if (frame->texture == nil) {
        atomic_fetch_add_explicit(&g_skipped, 1u, memory_order_relaxed);
    }
    [frames addObject:frame];
    return frame;
}

static void bh_mac_publish_camera_frames(NSArray<BhMacCameraFrame *> *frames, BOOL completed) {
    for (BhMacCameraFrame *frame in frames) {
        if (frame->texture != nil) {
            [frame->camera finishBuffer:frame->buffer ticket:frame->ticket ptsNs:frame->ptsNs completed:completed];
        }
    }
}

static void bh_mac_finish_job(BhMacEncodeJob *job, id<MTLCommandBuffer> completed) {
    BhMacVideoEncoder *encoder = job->encoder;
    BhMacConvertedFrame *frame = job->convertedFrame;
    BOOL producer = frame != nil && !job->reusedConverted;
    if (completed.status != MTLCommandBufferStatusCompleted) {
        if (producer) {
            atomic_store_explicit(&frame->state, BH_MAC_CONVERT_FAILED, memory_order_release);
            dispatch_group_leave(frame->ready);
        }
        bh_mac_push_event(BH_EV_GPU_LOST, (uint32_t)completed.error.code, encoder->handle, 0u, 0u);
        [encoder leaveGpuEncode];
        return;
    }
    if (producer) {
        atomic_store_explicit(&frame->state, BH_MAC_CONVERT_READY, memory_order_release);
        dispatch_group_leave(frame->ready);
    }
    dispatch_async(encoder->encodeQueue, ^{
        @autoreleasepool {
            if (frame != nil && job->reusedConverted) {
                bool waited = dispatch_group_wait(frame->ready, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) == 0;
                uint32_t state = atomic_load_explicit(&frame->state, memory_order_acquire);
                if (!waited || state != BH_MAC_CONVERT_READY) {
                    bh_mac_push_event(BH_EV_GPU_LOST, 0u, job->encoder->handle, 0u, 0u);
                    [job->encoder leaveGpuEncode];
                    return;
                }
            }
            [job->encoder encodePixelBuffer:job->pixelBuffer ptsNs:job->ptsNs keyframe:job->keyframe];
        }
        [job->encoder leaveGpuEncode];
    });
}

@interface BhMacFrameTiming : NSObject {
@public
    _Atomic uint32_t pending;
    _Atomic uint64_t gpuNs;
}
@end

@implementation BhMacFrameTiming
@end

static void bh_mac_finish_timing(BhMacFrameTiming *timing, id<MTLCommandBuffer> completed) {
    double seconds = completed.GPUEndTime - completed.GPUStartTime;
    if (completed.status == MTLCommandBufferStatusCompleted && seconds > 0.0) {
        atomic_fetch_add_explicit(&timing->gpuNs, (uint64_t)(seconds * 1e9), memory_order_relaxed);
    }
    if (atomic_fetch_sub_explicit(&timing->pending, 1u, memory_order_acq_rel) == 1u) {
        uint64_t total = atomic_load_explicit(&timing->gpuNs, memory_order_relaxed);
        if (total > 0u) {
            bh_mac_record_gpu_time(total);
        }
    }
}

static bool bh_mac_pass_reads(const BhTargetPass *pass, const BhDrawItem *items, uint64_t texture) {
    for (uint32_t offset = 0; offset < pass->item_count; ++offset) {
        const BhDrawItem *item = &items[pass->first_item + offset];
        if (item->texture == texture || item->aux_texture == texture) {
            return true;
        }
    }
    return false;
}

static bool bh_mac_passes_conflict(const BhTargetPass *earlier, const BhTargetPass *later, const BhDrawItem *items) {
    return earlier->target == later->target || bh_mac_pass_reads(earlier, items, later->target)
        || bh_mac_pass_reads(later, items, earlier->target);
}

static NSIndexSet *bh_mac_deferred_passes(const BhTargetPass *passes, size_t n_passes, const BhDrawItem *items) {
    NSMutableIndexSet *deferred = [NSMutableIndexSet indexSet];
    for (size_t index = 0; index < n_passes; ++index) {
        BhMacPreview *preview = bh_mac_lookup(passes[index].target, BhMacPreview.class);
        if (preview != nil) {
            if (atomic_load_explicit(&preview->visible, memory_order_acquire) != 0u
                && atomic_load_explicit(&preview->unseen, memory_order_acquire) == 0u) {
                [deferred addIndex:index];
            }
            continue;
        }
        for (NSUInteger earlier = deferred.firstIndex; earlier != NSNotFound; earlier = [deferred indexGreaterThanIndex:earlier]) {
            if (bh_mac_passes_conflict(&passes[earlier], &passes[index], items)) {
                [deferred addIndex:index];
                break;
            }
        }
    }
    return deferred;
}

static BhMacFrameWork *bh_mac_begin_work(BhMacScratchFrame *scratch, const BhDrawItem *items, BhMacUniformBytes uniforms) {
    BhMacFrameWork *work = [[BhMacFrameWork alloc] init];
    work->commands = [g_queue commandBuffer];
    work->scratch = scratch;
    work->items = items;
    work->uniforms = uniforms;
    return work;
}

static void bh_mac_encode_target(BhMacFrameWork *work, const BhTargetPass *pass, size_t passIndex, bool presenting) {
    BhMacVideoEncoder *encoder = bh_mac_lookup(pass->target, BhMacVideoEncoder.class);
    if (encoder != nil) {
        BhMacEncodeJob *job = bh_mac_encode_pass(work, encoder, pass, passIndex);
        if (job == nil) {
            atomic_fetch_add_explicit(&g_skipped, 1u, memory_order_relaxed);
        } else {
            [work->jobs addObject:job];
        }
        return;
    }
    BhMacPreview *preview = bh_mac_lookup(pass->target, BhMacPreview.class);
    if (preview != nil) {
        BhMacPreviewFrame *frame = presenting ? bh_mac_preview_frame(preview, work->previews) : nil;
        if (frame != nil && frame->drawable != nil) {
            bh_mac_render_pass(work, frame->drawable.texture, pass, false);
        }
        return;
    }
    BhMacVirtualCam *camera = bh_mac_lookup(pass->target, BhMacVirtualCam.class);
    if (camera != nil) {
        BhMacCameraFrame *frame = bh_mac_camera_frame(camera, work->cameras);
        if (frame->texture != nil) {
            frame->ptsNs = pass->pts_ns;
            bh_mac_render_pass(work, frame->texture, pass, false);
        }
        return;
    }
    BhMacTexture *target = bh_mac_lookup(pass->target, BhMacTexture.class);
    if (target == nil || (target->primary.usage & MTLTextureUsageRenderTarget) == 0) {
        return;
    }
    [work->held addObject:target];
    bh_mac_forget_conversions(work, target);
    atomic_fetch_add_explicit(&target->contentVersion, 1u, memory_order_release);
    bh_mac_render_pass(work, target->primary, pass, !target->premultiplied);
    if ((pass->flags & BH_PASS_PROBE_TEXEL) != 0u) {
        BhMacTexelProbe *probe = bh_mac_schedule_texel_probe(work->commands, target, pass);
        if (probe != nil) {
            [work->probes addObject:probe];
        }
    }
}

static void bh_mac_commit_work(BhMacFrameWork *work, BhMacFrameTiming *timing, dispatch_semaphore_t in_flight) {
    NSArray<BhMacEncodeJob *> *jobs = work->jobs;
    NSArray<BhMacCameraFrame *> *cameras = work->cameras;
    NSMutableArray *held = work->held;
    [work->commands addCompletedHandler:^(id<MTLCommandBuffer> completed) {
        bh_mac_finish_timing(timing, completed);
        if (completed.status != MTLCommandBufferStatusCompleted) {
            atomic_fetch_add_explicit(&g_lost_frames, 1u, memory_order_relaxed);
        }
        for (BhMacEncodeJob *job in jobs) {
            bh_mac_finish_job(job, completed);
        }
        bh_mac_publish_camera_frames(cameras, completed.status == MTLCommandBufferStatusCompleted);
        [held removeAllObjects];
        if (in_flight != nil) {
            dispatch_semaphore_signal(in_flight);
        }
    }];
    [work->commands commit];
}

uint64_t bh_gfx_submit(
    const BhFramePlanHead *head,
    const BhTargetPass *passes,
    size_t n_passes,
    const BhDrawItem *items,
    size_t n_items,
    const uint8_t *uniforms,
    size_t n_uniforms
) {
    if (head == NULL || head->abi != BH_ABI_VERSION || (n_passes > 0u && passes == NULL)
        || (n_items > 0u && items == NULL) || !bh_mac_gfx_start()) {
        bh_common_set_error("invalid frame plan");
        return 0u;
    }
    for (size_t index = 0; index < n_passes; ++index) {
        if (!bh_mac_pass_in_range(&passes[index], n_items)) {
            bh_common_set_error("frame plan pass refers to items outside the item list");
            return 0u;
        }
    }
    @autoreleasepool {
        NSIndexSet *deferred = bh_mac_deferred_passes(passes, n_passes, items);
        if (dispatch_semaphore_wait(g_in_flight, dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC)) != 0) {
            atomic_fetch_add_explicit(&g_skipped, 1u, memory_order_relaxed);
            bh_common_set_error("GPU is more than three frames behind");
            return 0u;
        }
        BhMacScratchFrame *scratch = [[BhMacScratchFrame alloc] init];
        BhMacUniformBytes uniform_bytes = {.bytes = uniforms, .length = uniforms != NULL ? n_uniforms : 0u};
        BhMacFrameTiming *timing = [[BhMacFrameTiming alloc] init];
        atomic_store_explicit(&timing->pending, deferred.count > 0u ? 2u : 1u, memory_order_relaxed);

        BhMacFrameWork *program = bh_mac_begin_work(scratch, items, uniform_bytes);
        program->passes = passes;
        program->passCount = n_passes;
        for (size_t index = 0; index < n_passes; ++index) {
            if (![deferred containsIndex:index]) {
                bh_mac_encode_target(program, &passes[index], index, false);
            }
        }
        bh_mac_commit_work(program, timing, g_in_flight);

        BhMacFrameWork *presentation = deferred.count > 0u ? bh_mac_begin_work(scratch, items, uniform_bytes) : nil;
        if (presentation != nil) {
            for (NSUInteger index = deferred.firstIndex; index != NSNotFound; index = [deferred indexGreaterThanIndex:index]) {
                bh_mac_encode_target(presentation, &passes[index], index, true);
            }
            bh_mac_present_frames(presentation->commands, presentation->previews);
            bh_mac_commit_work(presentation, timing, nil);
        }
        [scratch keepOnlyUsed];
        bh_mac_report_texels(program);
        if (presentation != nil) {
            bh_mac_report_texels(presentation);
        }
        if (head->deadline_ns != 0u && bh_now_ns() > head->deadline_ns) {
            atomic_fetch_add_explicit(&g_late, 1u, memory_order_relaxed);
        }
    }
    return atomic_fetch_add_explicit(&g_frames, 1u, memory_order_relaxed) + 1u;
}

uint64_t bh_gfx_lost_frames(void) {
    return atomic_load_explicit(&g_lost_frames, memory_order_relaxed);
}

static int bh_mac_compare_samples(const void *left, const void *right) {
    uint64_t a = *(const uint64_t *)left;
    uint64_t b = *(const uint64_t *)right;
    return a < b ? -1 : (a > b ? 1 : 0);
}

static void bh_mac_refresh_percentiles_locked(void) {
    uint64_t now = bh_now_ns();
    uint64_t recorded = g_gpu_sample_count;
    bool changed = recorded != g_cached_sample_count;
    bool due = recorded < BH_MAC_TIMING_WARMUP_SAMPLES || g_cached_sample_count == 0u
        || (changed && now - g_last_sort_ns >= BH_MAC_TIMING_REFRESH_NS);
    if (recorded == 0u || !due) {
        return;
    }
    uint64_t sorted[BH_MAC_TIMING_SAMPLES];
    uint64_t count = MIN(recorded, (uint64_t)BH_MAC_TIMING_SAMPLES);
    memcpy(sorted, g_gpu_samples, (size_t)count * sizeof(uint64_t));
    qsort(sorted, (size_t)count, sizeof(uint64_t), bh_mac_compare_samples);
    g_cached_gpu_ns_p50 = sorted[(count - 1u) * 50u / 100u];
    g_cached_gpu_ns_p99 = sorted[(count - 1u) * 99u / 100u];
    g_cached_sample_count = recorded;
    g_last_sort_ns = now;
}

uint32_t bh_gfx_stats(BhGfxStats *out) {
    if (out == NULL) {
        return 0u;
    }
    memset(out, 0, sizeof(*out));
    os_unfair_lock_lock(&g_timing_lock);
    bh_mac_refresh_percentiles_locked();
    out->gpu_ns_p50 = g_cached_gpu_ns_p50;
    out->gpu_ns_p99 = g_cached_gpu_ns_p99;
    os_unfair_lock_unlock(&g_timing_lock);
    out->frames = atomic_load_explicit(&g_frames, memory_order_relaxed);
    out->skipped = atomic_load_explicit(&g_skipped, memory_order_relaxed);
    out->late = atomic_load_explicit(&g_late, memory_order_relaxed);
    out->readback_bytes = atomic_load_explicit(&g_readback_bytes, memory_order_relaxed);
    out->texture_bytes = atomic_load_explicit(&g_texture_bytes, memory_order_relaxed);
    return 1u;
}

static id<MTLBuffer> bh_mac_copy_target(id<MTLTexture> source, size_t bytes) {
    id<MTLBuffer> staging = [g_device newBufferWithLength:bytes options:MTLResourceStorageModeShared];
    if (staging == nil) {
        return nil;
    }
    id<MTLCommandBuffer> commands = [g_queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [commands blitCommandEncoder];
    [blit copyFromTexture:source
                 sourceSlice:0
                 sourceLevel:0
                sourceOrigin:MTLOriginMake(0, 0, 0)
                  sourceSize:MTLSizeMake(source.width, source.height, 1)
                    toBuffer:staging
           destinationOffset:0
      destinationBytesPerRow:source.width * 4u
    destinationBytesPerImage:bytes];
    [blit endEncoding];
    [commands commit];
    [commands waitUntilCompleted];
    return commands.status == MTLCommandBufferStatusCompleted ? staging : nil;
}

uint32_t bh_gfx_readback_rgba(uint64_t target_handle, uint8_t *rgba_out, size_t capacity, uint32_t *w_out, uint32_t *h_out) {
    if (rgba_out == NULL || w_out == NULL || h_out == NULL) {
        bh_common_set_error("target readback needs a pixel buffer and size outputs");
        return 0u;
    }
    *w_out = 0u;
    *h_out = 0u;
    @autoreleasepool {
        BhMacTexture *target = bh_mac_lookup(target_handle, BhMacTexture.class);
        if (target == nil || (target->primary.usage & MTLTextureUsageRenderTarget) == 0
            || target->primary.pixelFormat != MTLPixelFormatBGRA8Unorm) {
            bh_common_set_error("target readback needs a canvas or scratch target");
            return 0u;
        }
        size_t bytes = (size_t)target->width * target->height * 4u;
        if (capacity < bytes) {
            bh_common_set_error("target readback buffer is smaller than the target");
            return 0u;
        }
        id<MTLBuffer> staging = bh_mac_copy_target(target->primary, bytes);
        if (staging == nil) {
            bh_common_set_error("target readback failed on the GPU");
            return 0u;
        }
        const uint8_t *bgra = staging.contents;
        for (size_t offset = 0; offset < bytes; offset += 4u) {
            rgba_out[offset] = bgra[offset + 2u];
            rgba_out[offset + 1u] = bgra[offset + 1u];
            rgba_out[offset + 2u] = bgra[offset];
            rgba_out[offset + 3u] = bgra[offset + 3u];
        }
        *w_out = target->width;
        *h_out = target->height;
    }
    return 1u;
}
