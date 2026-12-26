#include <d3dcompiler.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "win_internal.h"

#define BH_QUERY_SLOTS 8u
#define BH_TIMING_SAMPLES 256u
#define BH_OUTPUT_VIEWS 24u
#define BH_SHARED_SLOTS 64u
#define BH_BLEND_MODES 7u
#define BH_MAX_PRESENTS 8u
#define BH_SHADER_OPAQUE 1u
#define BH_SHADER_PREMULTIPLIED 2u
#define BH_SHADER_SOLID 4u
#define BH_SHADER_STRAIGHTEN 8u
#define BH_EFFECT_SLOTS 64u
#define BH_CUSTOM_EFFECT_BASE 0x40000000u
#define BH_EFFECT_GENERATION_MASK 0x3fffffu
#define BH_EFFECT_UNIFORM_LIMIT 65536u
#define BH_EFFECT_TEXTURE_LIMIT 2u
#define BH_SCRATCH_SLOTS 64u
#define BH_SCRATCH_IDLE_SUBMITS 8u
#define BH_SCRATCH_INPUT 0u
#define BH_SCRATCH_OUTPUT 1u
#define BH_PERCENTILE_MIN_SAMPLES 8u
#define BH_PERCENTILE_REFRESH_NS 250000000ull

typedef struct BhEffect {
    uint32_t id;
    ID3D11PixelShader *shader;
    ID3D11Buffer *uniforms;
    uint32_t uniform_capacity;
} BhEffect;

typedef struct BhScratch {
    uint32_t width;
    uint32_t height;
    uint64_t used_at;
    ID3D11Texture2D *textures[2];
    ID3D11ShaderResourceView *views[2];
    ID3D11RenderTargetView *targets[2];
} BhScratch;

typedef struct BhOutputView {
    ID3D11Texture2D *texture;
    uint32_t slice;
    ID3D11VideoProcessorOutputView *view;
} BhOutputView;

struct BhConverter {
    ID3D11VideoProcessorEnumerator *enumerator;
    ID3D11VideoProcessor *processor;
    BhOutputView outputs[BH_OUTPUT_VIEWS];
    uint32_t output_count;
};

typedef struct BhNv12Share {
    const BhTargetPass *pass;
    uint32_t width;
    uint32_t height;
    IMFSample *sample;
    ID3D11Texture2D *texture;
    uint32_t slice;
} BhNv12Share;

typedef struct BhItemConstants {
    float row_x[4];
    float row_y[4];
    float target_width;
    float target_height;
    float opacity;
    uint32_t mode;
    float uv[4];
    float solid_color[4];
} BhItemConstants;

typedef struct BhTimingQuery {
    ID3D11Query *disjoint;
    ID3D11Query *begin;
    ID3D11Query *end;
    bool pending;
} BhTimingQuery;

typedef struct BhSharedEntry {
    uint64_t shared_handle;
    HANDLE identity;
    uint64_t object;
} BhSharedEntry;

typedef struct BhGfxState {
    IDXGIFactory2 *factory;
    ID3D11Device *device;
    ID3D11DeviceContext *context;
    ID3D11VideoDevice *video_device;
    ID3D11VideoContext *video_context;
    ID3D11VertexShader *vertex_shader;
    ID3D11PixelShader *pixel_shader;
    ID3D11Buffer *constants;
    ID3D11SamplerState *point_sampler;
    ID3D11SamplerState *linear_sampler;
    ID3D11BlendState *blend_states[BH_BLEND_MODES];
    ID3D11RasterizerState *rasterizer;
    BhTimingQuery queries[BH_QUERY_SLOTS];
    uint32_t next_query;
    uint64_t timing_samples[BH_TIMING_SAMPLES];
    uint64_t timing_count;
    BhSharedEntry shared[BH_SHARED_SLOTS];
    uint32_t next_shared;
    BhEffect effects[BH_EFFECT_SLOTS];
    uint32_t effect_generation;
    BhScratch scratch[BH_SCRATCH_SLOTS];
    uint64_t submit_clock;
    uint32_t vendor;
    bool multithread_protected;
} BhGfxState;

typedef struct BhGfxCounters {
    _Atomic uint64_t frames;
    _Atomic uint64_t skipped;
    _Atomic uint64_t late;
    _Atomic uint64_t texture_bytes;
    _Atomic uint64_t readback_bytes;
} BhGfxCounters;

typedef struct BhGpuPercentiles {
    SRWLOCK lock;
    size_t count;
    uint64_t sorted_at_ns;
    uint64_t p50_ns;
    uint64_t p99_ns;
} BhGpuPercentiles;

static BhGfxState g_gfx;
static BhGfxCounters g_counters;
static BhGpuPercentiles g_percentiles = {SRWLOCK_INIT, 0u, 0u, 0u, 0u};
static BhGfxObject *g_vcam_object;
static uint64_t g_vcam_handle;
static CRITICAL_SECTION g_gfx_critical;
static INIT_ONCE g_gfx_critical_once = INIT_ONCE_STATIC_INIT;

static const char g_shader_source[] =
    "cbuffer Item : register(b0) { float4 row_x; float4 row_y; float2 target_size; float opacity; uint mode; float4 uv_rect; float4 solid_color; };\n"
    "Texture2D source : register(t0);\n"
    "SamplerState source_sampler : register(s0);\n"
    "struct Varying { float4 position : SV_Position; float2 uv : TEXCOORD0; };\n"
    "Varying vertex_main(uint id : SV_VertexID) {\n"
    "    float2 corner = float2(id & 1, id >> 1);\n"
    "    float2 pixel = float2(dot(row_x.xyz, float3(corner, 1.0)), dot(row_y.xyz, float3(corner, 1.0)));\n"
    "    Varying result;\n"
    "    result.position = float4(pixel / target_size * float2(2.0, -2.0) + float2(-1.0, 1.0), 0.0, 1.0);\n"
    "    result.uv = lerp(uv_rect.xy, uv_rect.zw, corner);\n"
    "    return result;\n"
    "}\n"
    "float4 pixel_main(Varying input) : SV_Target {\n"
    "    float4 color = (mode & 4) ? solid_color : source.Sample(source_sampler, input.uv);\n"
    "    if (mode & 1) { color.a = 1.0; }\n"
    "    if ((mode & 8) && color.a > 0.0) { color.rgb = saturate(color.rgb / color.a); }\n"
    "    if ((mode & 2) == 0) { color.rgb *= color.a; }\n"
    "    return color * opacity;\n"
    "}\n";

static uint64_t bh_counter_add(_Atomic uint64_t *counter, uint64_t amount) {
    return atomic_fetch_add_explicit(counter, amount, memory_order_relaxed) + amount;
}

static void bh_counter_subtract(_Atomic uint64_t *counter, uint64_t amount) {
    atomic_fetch_sub_explicit(counter, amount, memory_order_relaxed);
}

static uint64_t bh_counter_read(_Atomic uint64_t *counter) {
    return atomic_load_explicit(counter, memory_order_relaxed);
}

static void bh_counters_reset(void) {
    atomic_store_explicit(&g_counters.frames, 0u, memory_order_relaxed);
    atomic_store_explicit(&g_counters.skipped, 0u, memory_order_relaxed);
    atomic_store_explicit(&g_counters.late, 0u, memory_order_relaxed);
    atomic_store_explicit(&g_counters.texture_bytes, 0u, memory_order_relaxed);
    atomic_store_explicit(&g_counters.readback_bytes, 0u, memory_order_relaxed);
}

static void bh_percentiles_store(size_t count, uint64_t sorted_at_ns, uint64_t p50_ns, uint64_t p99_ns) {
    AcquireSRWLockExclusive(&g_percentiles.lock);
    g_percentiles.count = count;
    g_percentiles.sorted_at_ns = sorted_at_ns;
    g_percentiles.p50_ns = p50_ns;
    g_percentiles.p99_ns = p99_ns;
    ReleaseSRWLockExclusive(&g_percentiles.lock);
}

static BOOL CALLBACK bh_gfx_init_critical(PINIT_ONCE once, PVOID parameter, PVOID *context) {
    (void)once;
    (void)parameter;
    (void)context;
    InitializeCriticalSection(&g_gfx_critical);
    return TRUE;
}

void bh_gfx_lock(void) {
    InitOnceExecuteOnce(&g_gfx_critical_once, bh_gfx_init_critical, NULL, NULL);
    EnterCriticalSection(&g_gfx_critical);
}

void bh_gfx_unlock(void) {
    LeaveCriticalSection(&g_gfx_critical);
}

ID3D11Device *bh_gfx_device(void) {
    return g_gfx.device;
}

ID3D11Device *bh_gfx_retain_device(void) {
    bh_gfx_lock();
    ID3D11Device *device = g_gfx.device;
    if (device != NULL) {
        ID3D11Device_AddRef(device);
    }
    bh_gfx_unlock();
    return device;
}

bool bh_gfx_multithread_protected(void) {
    return g_gfx.multithread_protected;
}

ID3D11DeviceContext *bh_gfx_context(void) {
    return g_gfx.context;
}

IDXGIFactory2 *bh_gfx_factory(void) {
    return g_gfx.factory;
}

uint32_t bh_gfx_vendor(void) {
    return g_gfx.vendor;
}

ID3D11VideoDevice *bh_gfx_video_device(void) {
    return g_gfx.video_device;
}

ID3D11VideoContext *bh_gfx_video_context(void) {
    return g_gfx.video_context;
}

void bh_gfx_count_readback(uint64_t bytes) {
    bh_counter_add(&g_counters.readback_bytes, bytes);
}

bool bh_gfx_pick_adapter(IDXGIFactory1 *factory, IDXGIAdapter1 **adapter_out) {
    IDXGIAdapter1 *best = NULL;
    SIZE_T best_memory = 0;
    IDXGIAdapter1 *adapter = NULL;
    for (UINT i = 0; IDXGIFactory1_EnumAdapters1(factory, i, &adapter) == S_OK; ++i) {
        DXGI_ADAPTER_DESC1 desc;
        if (SUCCEEDED(IDXGIAdapter1_GetDesc1(adapter, &desc)) && (desc.Flags & DXGI_ADAPTER_FLAG_SOFTWARE) == 0 &&
            (best == NULL || desc.DedicatedVideoMemory > best_memory)) {
            BH_RELEASE(best);
            best = adapter;
            best_memory = desc.DedicatedVideoMemory;
        } else {
            IDXGIAdapter1_Release(adapter);
        }
        adapter = NULL;
    }
    *adapter_out = best;
    return best != NULL;
}

static bool bh_gfx_compile(const char *entry, const char *profile, ID3DBlob **blob_out) {
    ID3DBlob *errors = NULL;
    HRESULT result = D3DCompile(g_shader_source, sizeof(g_shader_source) - 1, NULL, NULL, NULL, entry, profile,
                                D3DCOMPILE_OPTIMIZATION_LEVEL3, 0, blob_out, &errors);
    BH_RELEASE(errors);
    if (FAILED(result)) {
        bh_win_fail("D3DCompile", result);
        return false;
    }
    return true;
}

static bool bh_gfx_create_pipeline(void) {
    ID3DBlob *vertex_blob = NULL;
    ID3DBlob *pixel_blob = NULL;
    bool ok = bh_gfx_compile("vertex_main", "vs_5_0", &vertex_blob) && bh_gfx_compile("pixel_main", "ps_5_0", &pixel_blob);
    ok = ok && SUCCEEDED(ID3D11Device_CreateVertexShader(g_gfx.device, ID3D10Blob_GetBufferPointer(vertex_blob),
                                                         ID3D10Blob_GetBufferSize(vertex_blob), NULL, &g_gfx.vertex_shader));
    ok = ok && SUCCEEDED(ID3D11Device_CreatePixelShader(g_gfx.device, ID3D10Blob_GetBufferPointer(pixel_blob),
                                                        ID3D10Blob_GetBufferSize(pixel_blob), NULL, &g_gfx.pixel_shader));
    BH_RELEASE(vertex_blob);
    BH_RELEASE(pixel_blob);

    D3D11_BUFFER_DESC buffer = {0};
    buffer.ByteWidth = sizeof(BhItemConstants);
    buffer.Usage = D3D11_USAGE_DYNAMIC;
    buffer.BindFlags = D3D11_BIND_CONSTANT_BUFFER;
    buffer.CPUAccessFlags = D3D11_CPU_ACCESS_WRITE;
    ok = ok && SUCCEEDED(ID3D11Device_CreateBuffer(g_gfx.device, &buffer, NULL, &g_gfx.constants));

    D3D11_SAMPLER_DESC sampler = {0};
    sampler.AddressU = D3D11_TEXTURE_ADDRESS_CLAMP;
    sampler.AddressV = D3D11_TEXTURE_ADDRESS_CLAMP;
    sampler.AddressW = D3D11_TEXTURE_ADDRESS_CLAMP;
    sampler.MaxLOD = D3D11_FLOAT32_MAX;
    sampler.Filter = D3D11_FILTER_MIN_MAG_MIP_POINT;
    ok = ok && SUCCEEDED(ID3D11Device_CreateSamplerState(g_gfx.device, &sampler, &g_gfx.point_sampler));
    sampler.Filter = D3D11_FILTER_MIN_MAG_MIP_LINEAR;
    ok = ok && SUCCEEDED(ID3D11Device_CreateSamplerState(g_gfx.device, &sampler, &g_gfx.linear_sampler));

    static const struct {
        D3D11_BLEND source;
        D3D11_BLEND destination;
        D3D11_BLEND_OP operation;
        D3D11_BLEND source_alpha;
        D3D11_BLEND destination_alpha;
    } modes[BH_BLEND_MODES] = {
        {D3D11_BLEND_ONE, D3D11_BLEND_INV_SRC_ALPHA, D3D11_BLEND_OP_ADD, D3D11_BLEND_ONE, D3D11_BLEND_INV_SRC_ALPHA},
        {D3D11_BLEND_ONE, D3D11_BLEND_ONE, D3D11_BLEND_OP_ADD, D3D11_BLEND_ONE, D3D11_BLEND_ONE},
        {D3D11_BLEND_ONE, D3D11_BLEND_ONE, D3D11_BLEND_OP_REV_SUBTRACT, D3D11_BLEND_ZERO, D3D11_BLEND_ONE},
        {D3D11_BLEND_ONE, D3D11_BLEND_INV_SRC_COLOR, D3D11_BLEND_OP_ADD, D3D11_BLEND_ONE, D3D11_BLEND_INV_SRC_ALPHA},
        {D3D11_BLEND_DEST_COLOR, D3D11_BLEND_INV_SRC_ALPHA, D3D11_BLEND_OP_ADD, D3D11_BLEND_ONE, D3D11_BLEND_INV_SRC_ALPHA},
        {D3D11_BLEND_ONE, D3D11_BLEND_ONE, D3D11_BLEND_OP_MAX, D3D11_BLEND_ONE, D3D11_BLEND_INV_SRC_ALPHA},
        {D3D11_BLEND_ONE, D3D11_BLEND_ONE, D3D11_BLEND_OP_MIN, D3D11_BLEND_ONE, D3D11_BLEND_INV_SRC_ALPHA},
    };
    for (uint32_t i = 0; i < BH_BLEND_MODES && ok; ++i) {
        D3D11_BLEND_DESC blend = {0};
        blend.RenderTarget[0].BlendEnable = TRUE;
        blend.RenderTarget[0].SrcBlend = modes[i].source;
        blend.RenderTarget[0].DestBlend = modes[i].destination;
        blend.RenderTarget[0].BlendOp = modes[i].operation;
        blend.RenderTarget[0].SrcBlendAlpha = modes[i].source_alpha;
        blend.RenderTarget[0].DestBlendAlpha = modes[i].destination_alpha;
        blend.RenderTarget[0].BlendOpAlpha = D3D11_BLEND_OP_ADD;
        blend.RenderTarget[0].RenderTargetWriteMask = D3D11_COLOR_WRITE_ENABLE_ALL;
        ok = SUCCEEDED(ID3D11Device_CreateBlendState(g_gfx.device, &blend, &g_gfx.blend_states[i]));
    }

    D3D11_RASTERIZER_DESC raster = {0};
    raster.FillMode = D3D11_FILL_SOLID;
    raster.CullMode = D3D11_CULL_NONE;
    raster.ScissorEnable = TRUE;
    raster.DepthClipEnable = TRUE;
    ok = ok && SUCCEEDED(ID3D11Device_CreateRasterizerState(g_gfx.device, &raster, &g_gfx.rasterizer));

    D3D11_QUERY_DESC disjoint = {D3D11_QUERY_TIMESTAMP_DISJOINT, 0};
    D3D11_QUERY_DESC timestamp = {D3D11_QUERY_TIMESTAMP, 0};
    for (uint32_t i = 0; i < BH_QUERY_SLOTS && ok; ++i) {
        ok = SUCCEEDED(ID3D11Device_CreateQuery(g_gfx.device, &disjoint, &g_gfx.queries[i].disjoint)) &&
             SUCCEEDED(ID3D11Device_CreateQuery(g_gfx.device, &timestamp, &g_gfx.queries[i].begin)) &&
             SUCCEEDED(ID3D11Device_CreateQuery(g_gfx.device, &timestamp, &g_gfx.queries[i].end));
    }
    return ok;
}

static void bh_gfx_release_device(void) {
    for (uint32_t i = 0; i < BH_QUERY_SLOTS; ++i) {
        BH_RELEASE(g_gfx.queries[i].disjoint);
        BH_RELEASE(g_gfx.queries[i].begin);
        BH_RELEASE(g_gfx.queries[i].end);
    }
    for (uint32_t i = 0; i < BH_BLEND_MODES; ++i) {
        BH_RELEASE(g_gfx.blend_states[i]);
    }
    BH_RELEASE(g_gfx.rasterizer);
    BH_RELEASE(g_gfx.point_sampler);
    BH_RELEASE(g_gfx.linear_sampler);
    BH_RELEASE(g_gfx.constants);
    BH_RELEASE(g_gfx.vertex_shader);
    BH_RELEASE(g_gfx.pixel_shader);
    BH_RELEASE(g_gfx.video_context);
    BH_RELEASE(g_gfx.video_device);
    if (g_gfx.context != NULL) {
        ID3D11DeviceContext_ClearState(g_gfx.context);
        ID3D11DeviceContext_Flush(g_gfx.context);
    }
    BH_RELEASE(g_gfx.context);
    BH_RELEASE(g_gfx.device);
    BH_RELEASE(g_gfx.factory);
    memset(&g_gfx, 0, sizeof(g_gfx));
    bh_counters_reset();
    bh_percentiles_store(0u, 0u, 0u, 0u);
}

static void bh_gfx_log_adapter_once(const DXGI_ADAPTER_DESC1 *desc) {
    static bool logged;
    wchar_t requested[8] = {0};
    if (logged || GetEnvironmentVariableW(L"BOBS_DIAG_ADAPTER", requested, 8u) != 1u || requested[0] != L'1') {
        return;
    }
    logged = true;
    uint8_t name[sizeof(desc->Description) * 2u];
    bh_win_utf8(desc->Description, name, sizeof(name));
    fprintf(stderr, "bobs d3d11 adapter: %s luid=%08lx:%08lx dedicated_video_memory=%llu\n", (const char *)name,
            (unsigned long)desc->AdapterLuid.HighPart, (unsigned long)desc->AdapterLuid.LowPart,
            (unsigned long long)desc->DedicatedVideoMemory);
    fflush(stderr);
}

static bool bh_gfx_create_device(void) {
    HRESULT result = CreateDXGIFactory1(&IID_IDXGIFactory2, (void **)&g_gfx.factory);
    if (FAILED(result)) {
        bh_win_fail("CreateDXGIFactory1", result);
        return false;
    }
    IDXGIAdapter1 *adapter = NULL;
    if (!bh_gfx_pick_adapter((IDXGIFactory1 *)g_gfx.factory, &adapter)) {
        bh_common_set_error("no hardware DXGI adapter");
        return false;
    }
    DXGI_ADAPTER_DESC1 adapter_desc;
    IDXGIAdapter1_GetDesc1(adapter, &adapter_desc);
    g_gfx.vendor = adapter_desc.VendorId;
    bh_gfx_log_adapter_once(&adapter_desc);
    static const D3D_FEATURE_LEVEL levels[] = {D3D_FEATURE_LEVEL_11_1, D3D_FEATURE_LEVEL_11_0};
    result = D3D11CreateDevice((IDXGIAdapter *)adapter, D3D_DRIVER_TYPE_UNKNOWN, NULL,
                               D3D11_CREATE_DEVICE_BGRA_SUPPORT | D3D11_CREATE_DEVICE_VIDEO_SUPPORT, levels, 2,
                               D3D11_SDK_VERSION, &g_gfx.device, NULL, &g_gfx.context);
    IDXGIAdapter1_Release(adapter);
    if (FAILED(result)) {
        bh_win_fail("D3D11CreateDevice", result);
        return false;
    }
    ID3D11Multithread *multithread = NULL;
    if (SUCCEEDED(ID3D11Device_QueryInterface(g_gfx.device, &IID_ID3D11Multithread, (void **)&multithread))) {
        ID3D11Multithread_SetMultithreadProtected(multithread, TRUE);
        g_gfx.multithread_protected = ID3D11Multithread_GetMultithreadProtected(multithread) != FALSE;
        ID3D11Multithread_Release(multithread);
    }
    result = ID3D11Device_QueryInterface(g_gfx.device, &IID_ID3D11VideoDevice, (void **)&g_gfx.video_device);
    if (SUCCEEDED(result)) {
        result = ID3D11DeviceContext_QueryInterface(g_gfx.context, &IID_ID3D11VideoContext, (void **)&g_gfx.video_context);
    }
    if (FAILED(result)) {
        bh_win_fail("D3D11 video interfaces", result);
        return false;
    }
    return bh_gfx_create_pipeline();
}

bool bh_gfx_ensure_device(void) {
    bh_win_prepare();
    bh_gfx_lock();
    bool ready = g_gfx.device != NULL;
    if (!ready) {
        ready = bh_gfx_create_device();
        if (!ready) {
            bh_gfx_release_device();
        }
    }
    bh_gfx_unlock();
    return ready;
}

static void bh_converter_destroy(BhConverter *converter) {
    if (converter == NULL) {
        return;
    }
    for (uint32_t i = 0; i < converter->output_count; ++i) {
        BH_RELEASE(converter->outputs[i].view);
    }
    BH_RELEASE(converter->processor);
    BH_RELEASE(converter->enumerator);
    free(converter);
}

static void bh_gfx_drop_video_input_locked(BhGfxObject *object) {
    BH_RELEASE(object->video_input);
    BH_RELEASE(object->video_enumerator);
}

static void bh_gfx_object_destroy_locked(BhGfxObject *object) {
    if (object == NULL) {
        return;
    }
    bh_converter_destroy(object->converter);
    bh_gfx_drop_video_input_locked(object);
    BH_RELEASE(object->shader_view);
    BH_RELEASE(object->target_view);
    BH_RELEASE(object->texture);
    bh_counter_subtract(&g_counters.texture_bytes, object->bytes);
    free(object);
}

static uint64_t bh_gfx_publish_object_locked(BhGfxObject *object) {
    uint64_t handle = bh_handle_add(BH_HANDLE_GFX, object);
    if (handle == 0u) {
        object->bytes = 0u;
        bh_gfx_object_destroy_locked(object);
        return 0u;
    }
    bh_counter_add(&g_counters.texture_bytes, object->bytes);
    return handle;
}

static BhGfxObject *bh_gfx_new_picture(BhGfxKind kind, uint32_t width, uint32_t height, uint32_t flags) {
    if (width == 0u || height == 0u || width > D3D11_REQ_TEXTURE2D_U_OR_V_DIMENSION || height > D3D11_REQ_TEXTURE2D_U_OR_V_DIMENSION) {
        bh_common_set_error("invalid texture size");
        return NULL;
    }
    if (!bh_gfx_ensure_device()) {
        return NULL;
    }
    BhGfxObject *object = (BhGfxObject *)calloc(1, sizeof(BhGfxObject));
    if (object != NULL) {
        object->kind = kind;
        object->width = width;
        object->height = height;
        object->flags = flags;
    }
    return object;
}

static HRESULT bh_gfx_create_texture_locked(BhGfxObject *object, DXGI_FORMAT format, const void *pixels) {
    D3D11_TEXTURE2D_DESC desc = {0};
    desc.Width = object->width;
    desc.Height = object->height;
    desc.MipLevels = 1;
    desc.ArraySize = 1;
    desc.Format = format;
    desc.SampleDesc.Count = 1;
    desc.Usage = D3D11_USAGE_DEFAULT;
    desc.BindFlags = D3D11_BIND_SHADER_RESOURCE | D3D11_BIND_RENDER_TARGET;
    D3D11_SUBRESOURCE_DATA initial = {pixels, object->width * 4u, 0};
    HRESULT result = ID3D11Device_CreateTexture2D(g_gfx.device, &desc, pixels != NULL ? &initial : NULL, &object->texture);
    if (SUCCEEDED(result)) {
        result = ID3D11Device_CreateShaderResourceView(g_gfx.device, (ID3D11Resource *)object->texture, NULL, &object->shader_view);
    }
    if (SUCCEEDED(result)) {
        result = ID3D11Device_CreateRenderTargetView(g_gfx.device, (ID3D11Resource *)object->texture, NULL, &object->target_view);
    }
    if (FAILED(result)) {
        BH_RELEASE(object->shader_view);
        BH_RELEASE(object->texture);
        bh_win_fail("texture creation", result);
    }
    return result;
}

static uint64_t bh_gfx_add_owned_texture(BhGfxKind kind, uint32_t width, uint32_t height, DXGI_FORMAT format,
                                         const void *pixels, uint32_t flags, BhVcam *vcam) {
    BhGfxObject *object = bh_gfx_new_picture(kind, width, height, flags);
    if (object == NULL) {
        return 0u;
    }
    object->vcam = vcam;
    bh_gfx_lock();
    if (g_gfx.device == NULL) {
        bh_gfx_unlock();
        free(object);
        bh_common_set_error("GPU device is shut down");
        return 0u;
    }
    uint64_t handle = 0u;
    if (FAILED(bh_gfx_create_texture_locked(object, format, pixels))) {
        bh_gfx_object_destroy_locked(object);
    } else {
        object->bytes = (uint64_t)width * height * 4u;
        handle = bh_gfx_publish_object_locked(object);
        if (handle != 0u && vcam != NULL) {
            g_vcam_object = object;
            g_vcam_handle = handle;
        }
    }
    bh_gfx_unlock();
    return handle;
}

uint64_t bh_gfx_add_texture(BhGfxKind kind, uint32_t width, uint32_t height, DXGI_FORMAT format, const void *pixels, uint32_t flags) {
    return bh_gfx_add_owned_texture(kind, width, height, format, pixels, flags, NULL);
}

ID3D11Texture2D *bh_gfx_texture_of(uint64_t handle) {
    BhGfxObject *object = (BhGfxObject *)bh_handle_get(handle, BH_HANDLE_GFX);
    return object != NULL ? object->texture : NULL;
}

bool bh_gfx_read_texels(uint64_t handle, uint32_t left, uint32_t top, uint32_t width, uint32_t height, uint32_t *texels_out) {
    bh_gfx_lock();
    BhGfxObject *object = (BhGfxObject *)bh_handle_get(handle, BH_HANDLE_GFX);
    bool inside = g_gfx.device != NULL && texels_out != NULL && object != NULL && object->texture != NULL && width != 0u &&
                  height != 0u && (uint64_t)left + width <= object->width && (uint64_t)top + height <= object->height;
    if (!inside) {
        bh_gfx_unlock();
        bh_common_set_error("texel readback is outside the texture");
        return false;
    }
    D3D11_TEXTURE2D_DESC desc;
    ID3D11Texture2D_GetDesc(object->texture, &desc);
    if (desc.Format != DXGI_FORMAT_B8G8R8A8_UNORM && desc.Format != DXGI_FORMAT_R8G8B8A8_UNORM) {
        bh_gfx_unlock();
        bh_common_set_error("texel readback needs a 4 byte per pixel texture");
        return false;
    }
    desc.Width = width;
    desc.Height = height;
    desc.Usage = D3D11_USAGE_STAGING;
    desc.BindFlags = 0u;
    desc.MiscFlags = 0u;
    desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    ID3D11Texture2D *staging = NULL;
    D3D11_MAPPED_SUBRESOURCE mapped;
    HRESULT result = ID3D11Device_CreateTexture2D(g_gfx.device, &desc, NULL, &staging);
    if (SUCCEEDED(result)) {
        D3D11_BOX box = {left, top, 0u, left + width, top + height, 1u};
        ID3D11DeviceContext_CopySubresourceRegion(g_gfx.context, (ID3D11Resource *)staging, 0, 0, 0, 0,
                                                  (ID3D11Resource *)object->texture, 0, &box);
        result = ID3D11DeviceContext_Map(g_gfx.context, (ID3D11Resource *)staging, 0, D3D11_MAP_READ, 0, &mapped);
    }
    if (SUCCEEDED(result)) {
        for (uint32_t row = 0; row < height; ++row) {
            memcpy(texels_out + (size_t)row * width, (const uint8_t *)mapped.pData + (size_t)row * mapped.RowPitch,
                   (size_t)width * sizeof(uint32_t));
        }
        ID3D11DeviceContext_Unmap(g_gfx.context, (ID3D11Resource *)staging, 0);
        bh_counter_add(&g_counters.readback_bytes, (uint64_t)width * height * sizeof(uint32_t));
    } else {
        bh_win_fail("texel readback", result);
    }
    BH_RELEASE(staging);
    bh_gfx_unlock();
    return SUCCEEDED(result);
}

static HRESULT bh_gfx_map_target_copy_locked(ID3D11Texture2D *source, ID3D11Texture2D **staging_out, D3D11_MAPPED_SUBRESOURCE *mapped) {
    D3D11_TEXTURE2D_DESC desc;
    ID3D11Texture2D_GetDesc(source, &desc);
    desc.Usage = D3D11_USAGE_STAGING;
    desc.BindFlags = 0u;
    desc.MiscFlags = 0u;
    desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    HRESULT result = ID3D11Device_CreateTexture2D(g_gfx.device, &desc, NULL, staging_out);
    if (FAILED(result)) {
        return result;
    }
    ID3D11DeviceContext_CopyResource(g_gfx.context, (ID3D11Resource *)*staging_out, (ID3D11Resource *)source);
    result = ID3D11DeviceContext_Map(g_gfx.context, (ID3D11Resource *)*staging_out, 0, D3D11_MAP_READ, 0, mapped);
    if (FAILED(result)) {
        BH_RELEASE(*staging_out);
    }
    return result;
}

static void bh_gfx_copy_rgba_rows(const D3D11_MAPPED_SUBRESOURCE *mapped, bool bgra, uint32_t width, uint32_t height, uint8_t *rgba_out) {
    size_t row_bytes = (size_t)width * 4u;
    for (uint32_t row = 0; row < height; ++row) {
        const uint8_t *source = (const uint8_t *)mapped->pData + (size_t)row * mapped->RowPitch;
        uint8_t *destination = rgba_out + row * row_bytes;
        if (!bgra) {
            memcpy(destination, source, row_bytes);
            continue;
        }
        for (size_t offset = 0; offset < row_bytes; offset += 4u) {
            destination[offset] = source[offset + 2u];
            destination[offset + 1u] = source[offset + 1u];
            destination[offset + 2u] = source[offset];
            destination[offset + 3u] = source[offset + 3u];
        }
    }
}

uint32_t bh_gfx_readback_rgba(uint64_t target_handle, uint8_t *rgba_out, size_t capacity, uint32_t *w_out, uint32_t *h_out) {
    if (rgba_out == NULL || w_out == NULL || h_out == NULL) {
        return bh_win_refuse("target readback needs a pixel buffer and size outputs");
    }
    *w_out = 0u;
    *h_out = 0u;
    bh_gfx_lock();
    BhGfxObject *object = (BhGfxObject *)bh_handle_get(target_handle, BH_HANDLE_GFX);
    if (g_gfx.device == NULL || object == NULL || object->kind != BH_GFX_TARGET) {
        bh_gfx_unlock();
        return bh_win_refuse("target readback needs a canvas or scratch target");
    }
    uint32_t width = object->width;
    uint32_t height = object->height;
    if (capacity < (size_t)width * height * 4u) {
        bh_gfx_unlock();
        return bh_win_refuse("target readback buffer is smaller than the target");
    }
    D3D11_TEXTURE2D_DESC desc;
    ID3D11Texture2D_GetDesc(object->texture, &desc);
    ID3D11Texture2D *staging = NULL;
    D3D11_MAPPED_SUBRESOURCE mapped;
    HRESULT result = bh_gfx_map_target_copy_locked(object->texture, &staging, &mapped);
    ID3D11DeviceContext *context = g_gfx.context;
    ID3D11DeviceContext_AddRef(context);
    bh_gfx_unlock();
    if (SUCCEEDED(result)) {
        bh_gfx_copy_rgba_rows(&mapped, desc.Format == DXGI_FORMAT_B8G8R8A8_UNORM, width, height, rgba_out);
    }
    bh_gfx_lock();
    if (SUCCEEDED(result)) {
        ID3D11DeviceContext_Unmap(context, (ID3D11Resource *)staging, 0);
    }
    BH_RELEASE(staging);
    ID3D11DeviceContext_Release(context);
    bh_gfx_unlock();
    if (FAILED(result)) {
        return bh_win_fail("target readback", result);
    }
    *w_out = width;
    *h_out = height;
    return 1u;
}

uint64_t bh_gfx_add_encoder_target(BhVideoEncoder *encoder, uint32_t width, uint32_t height) {
    BhGfxObject *object = bh_gfx_new_picture(BH_GFX_ENCODER_TARGET, width, height, BH_TEXTURE_PREMULTIPLIED);
    if (object == NULL) {
        return 0u;
    }
    object->encoder = encoder;
    bh_gfx_lock();
    uint64_t handle = bh_gfx_publish_object_locked(object);
    bh_gfx_unlock();
    return handle;
}

uint64_t bh_gfx_add_preview(BhPreview *preview) {
    BhGfxObject *object = (BhGfxObject *)calloc(1, sizeof(BhGfxObject));
    if (object == NULL) {
        return 0u;
    }
    object->kind = BH_GFX_PREVIEW;
    object->preview = preview;
    bh_gfx_lock();
    uint64_t handle = bh_gfx_publish_object_locked(object);
    bh_gfx_unlock();
    return handle;
}

uint64_t bh_gfx_add_vcam(BhVcam *vcam, uint32_t width, uint32_t height) {
    return bh_gfx_add_owned_texture(BH_GFX_VCAM, width, height, DXGI_FORMAT_B8G8R8A8_UNORM, NULL, BH_TEXTURE_PREMULTIPLIED,
                                    vcam);
}

static BhVcam *bh_gfx_take_vcam_locked(uint64_t handle) {
    BhGfxObject *found = (BhGfxObject *)bh_handle_get(handle, BH_HANDLE_GFX);
    if (found == NULL || found->kind != BH_GFX_VCAM) {
        return NULL;
    }
    BhVcam *vcam = found->vcam;
    g_vcam_object = NULL;
    g_vcam_handle = 0u;
    bh_gfx_object_destroy_locked((BhGfxObject *)bh_handle_take(handle, BH_HANDLE_GFX));
    return vcam;
}

BhVcam *bh_gfx_take_vcam(uint64_t handle) {
    bh_gfx_lock();
    BhVcam *vcam = bh_gfx_take_vcam_locked(handle);
    bh_gfx_unlock();
    return vcam;
}

uint64_t bh_gfx_take_any_vcam(BhVcam **vcam_out) {
    bh_gfx_lock();
    uint64_t handle = g_vcam_object != NULL ? g_vcam_handle : 0u;
    BhVcam *vcam = handle != 0u ? bh_gfx_take_vcam_locked(handle) : NULL;
    bh_gfx_unlock();
    *vcam_out = vcam;
    return vcam != NULL ? handle : 0u;
}

void bh_gfx_remove_encoder_target(uint64_t handle) {
    bh_gfx_lock();
    BhGfxObject *found = (BhGfxObject *)bh_handle_get(handle, BH_HANDLE_GFX);
    if (found != NULL && found->kind == BH_GFX_ENCODER_TARGET) {
        bh_gfx_object_destroy_locked((BhGfxObject *)bh_handle_take(handle, BH_HANDLE_GFX));
    }
    bh_gfx_unlock();
}

BhPreview *bh_gfx_preview_of(uint64_t handle) {
    BhGfxObject *object = (BhGfxObject *)bh_handle_get(handle, BH_HANDLE_GFX);
    return object != NULL ? object->preview : NULL;
}

BhPreview *bh_gfx_take_preview(uint64_t handle) {
    BhPreview *preview = NULL;
    bh_gfx_lock();
    BhGfxObject *found = (BhGfxObject *)bh_handle_get(handle, BH_HANDLE_GFX);
    if (found != NULL && found->kind == BH_GFX_PREVIEW) {
        preview = found->preview;
        bh_gfx_object_destroy_locked((BhGfxObject *)bh_handle_take(handle, BH_HANDLE_GFX));
    }
    bh_gfx_unlock();
    return preview;
}

static void bh_gfx_shared_entry_drop_locked(BhSharedEntry *entry) {
    bh_gfx_object_destroy_locked((BhGfxObject *)bh_handle_take(entry->object, BH_HANDLE_GFX));
    if (entry->identity != NULL) {
        CloseHandle(entry->identity);
    }
    memset(entry, 0, sizeof(*entry));
}

static uint64_t bh_gfx_open_shared_locked(uint64_t shared_handle, uint32_t flags) {
    ID3D11Device1 *device1 = NULL;
    HRESULT result = ID3D11Device_QueryInterface(g_gfx.device, &IID_ID3D11Device1, (void **)&device1);
    if (FAILED(result)) {
        bh_win_fail("ID3D11Device1", result);
        return 0u;
    }
    BhGfxObject *object = (BhGfxObject *)calloc(1, sizeof(BhGfxObject));
    if (object == NULL) {
        ID3D11Device1_Release(device1);
        return 0u;
    }
    object->kind = BH_GFX_TEXTURE;
    object->flags = flags;
    result = ID3D11Device1_OpenSharedResource1(device1, (HANDLE)(uintptr_t)shared_handle, &IID_ID3D11Texture2D,
                                               (void **)&object->texture);
    ID3D11Device1_Release(device1);
    if (SUCCEEDED(result)) {
        D3D11_TEXTURE2D_DESC desc;
        ID3D11Texture2D_GetDesc(object->texture, &desc);
        object->width = desc.Width;
        object->height = desc.Height;
        result = ID3D11Device_CreateShaderResourceView(g_gfx.device, (ID3D11Resource *)object->texture, NULL, &object->shader_view);
    }
    if (FAILED(result)) {
        bh_win_fail("OpenSharedResource1", result);
        bh_gfx_object_destroy_locked(object);
        return 0u;
    }
    return bh_gfx_publish_object_locked(object);
}

uint64_t bh_gfx_import_shared(uint64_t shared_handle, uint32_t flags, uint32_t *width_out, uint32_t *height_out) {
    if (shared_handle == 0u || !bh_gfx_ensure_device()) {
        return 0u;
    }
    bh_gfx_lock();
    if (g_gfx.device == NULL) {
        bh_gfx_unlock();
        return 0u;
    }
    BhSharedEntry *entry = NULL;
    for (uint32_t i = 0; i < BH_SHARED_SLOTS; ++i) {
        if (g_gfx.shared[i].shared_handle == shared_handle) {
            entry = &g_gfx.shared[i];
            break;
        }
    }
    if (entry != NULL && !CompareObjectHandles((HANDLE)(uintptr_t)shared_handle, entry->identity)) {
        bh_gfx_shared_entry_drop_locked(entry);
        entry = NULL;
    }
    if (entry == NULL) {
        uint64_t object = bh_gfx_open_shared_locked(shared_handle, flags);
        if (object != 0u) {
            entry = &g_gfx.shared[g_gfx.next_shared];
            g_gfx.next_shared = (g_gfx.next_shared + 1u) % BH_SHARED_SLOTS;
            if (entry->shared_handle != 0u) {
                bh_gfx_shared_entry_drop_locked(entry);
            }
            entry->shared_handle = shared_handle;
            entry->object = object;
            if (!DuplicateHandle(GetCurrentProcess(), (HANDLE)(uintptr_t)shared_handle, GetCurrentProcess(), &entry->identity, 0,
                                 FALSE, DUPLICATE_SAME_ACCESS)) {
                entry->identity = NULL;
            }
        }
    }
    uint64_t handle = 0u;
    if (entry != NULL) {
        handle = entry->object;
        BhGfxObject *object = (BhGfxObject *)bh_handle_get(handle, BH_HANDLE_GFX);
        if (object != NULL) {
            if (width_out != NULL) {
                *width_out = object->width;
            }
            if (height_out != NULL) {
                *height_out = object->height;
            }
        }
    }
    bh_gfx_unlock();
    return handle;
}

void bh_gfx_forget_shared(uint64_t shared_handle) {
    bh_gfx_lock();
    for (uint32_t i = 0; i < BH_SHARED_SLOTS; ++i) {
        if (g_gfx.shared[i].shared_handle == shared_handle && shared_handle != 0u) {
            bh_gfx_shared_entry_drop_locked(&g_gfx.shared[i]);
        }
    }
    bh_gfx_unlock();
}

static void bh_gfx_scratch_destroy_locked(BhScratch *scratch) {
    if (scratch->textures[BH_SCRATCH_INPUT] != NULL) {
        bh_counter_subtract(&g_counters.texture_bytes, (uint64_t)scratch->width * scratch->height * 8u);
    }
    for (uint32_t i = 0; i < 2u; ++i) {
        BH_RELEASE(scratch->targets[i]);
        BH_RELEASE(scratch->views[i]);
        BH_RELEASE(scratch->textures[i]);
    }
    memset(scratch, 0, sizeof(*scratch));
}

static void bh_gfx_effect_destroy_locked(BhEffect *effect) {
    BH_RELEASE(effect->uniforms);
    BH_RELEASE(effect->shader);
    memset(effect, 0, sizeof(*effect));
}

static BhEffect *bh_gfx_effect_find_locked(uint64_t id) {
    if (id < BH_CUSTOM_EFFECT_BASE || id > 0xffffffffull) {
        return NULL;
    }
    uint32_t slot = (uint32_t)(id - BH_CUSTOM_EFFECT_BASE) & 0xffu;
    return slot < BH_EFFECT_SLOTS && g_gfx.effects[slot].id == (uint32_t)id ? &g_gfx.effects[slot] : NULL;
}

static void bh_gfx_effect_release_locked(uint64_t id) {
    BhEffect *effect = bh_gfx_effect_find_locked(id);
    if (effect == NULL) {
        return;
    }
    bh_gfx_effect_destroy_locked(effect);
    for (uint32_t i = 0; i < BH_EFFECT_SLOTS; ++i) {
        if (g_gfx.effects[i].id != 0u) {
            return;
        }
    }
    for (uint32_t i = 0; i < BH_SCRATCH_SLOTS; ++i) {
        bh_gfx_scratch_destroy_locked(&g_gfx.scratch[i]);
    }
}

void bh_gfx_trim(void) {
    bh_gfx_lock();
    IDXGIDevice3 *device = NULL;
    if (g_gfx.device != NULL && SUCCEEDED(ID3D11Device_QueryInterface(g_gfx.device, &IID_IDXGIDevice3, (void **)&device))) {
        ID3D11DeviceContext_ClearState(g_gfx.context);
        ID3D11DeviceContext_Flush(g_gfx.context);
        IDXGIDevice3_Trim(device);
        IDXGIDevice3_Release(device);
    }
    bh_gfx_unlock();
}

void bh_gfx_release_all(void) {
    bh_gfx_lock();
    for (uint32_t i = 0; i < BH_EFFECT_SLOTS; ++i) {
        bh_gfx_effect_destroy_locked(&g_gfx.effects[i]);
    }
    for (uint32_t i = 0; i < BH_SCRATCH_SLOTS; ++i) {
        bh_gfx_scratch_destroy_locked(&g_gfx.scratch[i]);
    }
    for (uint32_t i = 0; i < BH_SHARED_SLOTS; ++i) {
        if (g_gfx.shared[i].shared_handle != 0u) {
            bh_gfx_shared_entry_drop_locked(&g_gfx.shared[i]);
        }
    }
    uint64_t handle = 0u;
    BhGfxObject *object = NULL;
    while ((object = (BhGfxObject *)bh_handle_take_any(BH_HANDLE_GFX, &handle)) != NULL) {
        if (object->preview != NULL) {
            bh_preview_destroy(object->preview);
        }
        bh_gfx_object_destroy_locked(object);
    }
    g_vcam_object = NULL;
    g_vcam_handle = 0u;
    bh_gfx_unlock();
}

void bh_gfx_shutdown(void) {
    bh_gfx_release_all();
    bh_gfx_lock();
    bh_gfx_release_device();
    bh_gfx_unlock();
}

uint64_t bh_gfx_effect(const BhEffectDesc *desc, const uint8_t *code, size_t code_len) {
    if (desc == NULL || code == NULL || code_len == 0u) {
        bh_common_set_error("effect needs a descriptor and HLSL source");
        return 0u;
    }
    if (desc->textures > BH_EFFECT_TEXTURE_LIMIT || desc->uniform_bytes > BH_EFFECT_UNIFORM_LIMIT) {
        bh_common_set_error("effect asks for too many textures or uniform bytes");
        return 0u;
    }
    if (!bh_gfx_ensure_device()) {
        return 0u;
    }
    ID3DBlob *blob = NULL;
    ID3DBlob *errors = NULL;
    HRESULT result = D3DCompile(code, code_len, NULL, NULL, NULL, "effect_fs", "ps_5_0", D3DCOMPILE_OPTIMIZATION_LEVEL3, 0, &blob,
                                &errors);
    if (FAILED(result)) {
        static const char no_output[] = "no compiler output";
        const char *text = errors != NULL ? (const char *)ID3D10Blob_GetBufferPointer(errors) : no_output;
        SIZE_T text_size = errors != NULL ? ID3D10Blob_GetBufferSize(errors) : sizeof(no_output) - 1u;
        char message[BH_ERROR_BUF_CAP];
        snprintf(message, sizeof(message), "effect compile failed: %.*s",
                 (int)(text_size < sizeof(message) ? text_size : sizeof(message)), text);
        bh_common_set_error(message);
        BH_RELEASE(errors);
        BH_RELEASE(blob);
        return 0u;
    }
    BH_RELEASE(errors);
    bh_gfx_lock();
    if (g_gfx.device == NULL) {
        bh_gfx_unlock();
        BH_RELEASE(blob);
        bh_common_set_error("GPU device is shut down");
        return 0u;
    }
    uint32_t slot = 0u;
    while (slot < BH_EFFECT_SLOTS && g_gfx.effects[slot].id != 0u) {
        slot += 1u;
    }
    uint64_t id = 0u;
    if (slot == BH_EFFECT_SLOTS) {
        bh_common_set_error("effect table is full");
    } else {
        BhEffect *effect = &g_gfx.effects[slot];
        result = ID3D11Device_CreatePixelShader(g_gfx.device, ID3D10Blob_GetBufferPointer(blob), ID3D10Blob_GetBufferSize(blob), NULL,
                                                &effect->shader);
        if (SUCCEEDED(result) && desc->uniform_bytes != 0u) {
            D3D11_BUFFER_DESC buffer = {0};
            effect->uniform_capacity = (desc->uniform_bytes + 15u) & ~15u;
            buffer.ByteWidth = effect->uniform_capacity;
            buffer.Usage = D3D11_USAGE_DYNAMIC;
            buffer.BindFlags = D3D11_BIND_CONSTANT_BUFFER;
            buffer.CPUAccessFlags = D3D11_CPU_ACCESS_WRITE;
            result = ID3D11Device_CreateBuffer(g_gfx.device, &buffer, NULL, &effect->uniforms);
        }
        if (SUCCEEDED(result)) {
            g_gfx.effect_generation = (g_gfx.effect_generation + 1u) & BH_EFFECT_GENERATION_MASK;
            effect->id = BH_CUSTOM_EFFECT_BASE + (g_gfx.effect_generation << 8) + slot;
            id = effect->id;
        } else {
            bh_win_fail("effect creation", result);
            bh_gfx_effect_destroy_locked(effect);
        }
    }
    bh_gfx_unlock();
    BH_RELEASE(blob);
    return id;
}

uint64_t bh_gfx_image(const BhImageDesc *desc, const uint8_t *pixels, size_t len) {
    if (desc == NULL || pixels == NULL) {
        bh_common_set_error("image needs a descriptor and pixels");
        return 0u;
    }
    if ((uint64_t)len < (uint64_t)desc->w * desc->h * 4u) {
        bh_common_set_error("image pixel buffer is too small");
        return 0u;
    }
    if (desc->format != BH_IMAGE_FORMAT_BGRA8 && desc->format != BH_IMAGE_FORMAT_RGBA8) {
        bh_common_set_error("unsupported image format");
        return 0u;
    }
    uint32_t flags = 0u;
    if ((desc->flags & 1u) != 0u) {
        flags |= BH_TEXTURE_PREMULTIPLIED;
    }
    if ((desc->flags & 2u) != 0u) {
        flags |= BH_TEXTURE_FLIP_Y;
    }
    DXGI_FORMAT format = desc->format == BH_IMAGE_FORMAT_RGBA8 ? DXGI_FORMAT_R8G8B8A8_UNORM : DXGI_FORMAT_B8G8R8A8_UNORM;
    return bh_gfx_add_texture(BH_GFX_TEXTURE, desc->w, desc->h, format, pixels, flags);
}

uint64_t bh_gfx_target(const BhTargetDesc *desc) {
    if (desc == NULL) {
        return 0u;
    }
    if (desc->kind != BH_TARGET_CANVAS && desc->kind != BH_TARGET_SCRATCH) {
        bh_common_set_error("preview, encoder and vcam targets come from their own open calls");
        return 0u;
    }
    DXGI_FORMAT format = desc->format == BH_IMAGE_FORMAT_RGBA8 ? DXGI_FORMAT_R8G8B8A8_UNORM : DXGI_FORMAT_B8G8R8A8_UNORM;
    return bh_gfx_add_texture(BH_GFX_TARGET, desc->w, desc->h, format, NULL,
                              desc->kind == BH_TARGET_CANVAS ? BH_TEXTURE_PREMULTIPLIED : 0u);
}

void bh_gfx_release(uint64_t object) {
    bh_gfx_lock();
    bh_gfx_effect_release_locked(object);
    BhGfxObject *found = (BhGfxObject *)bh_handle_get(object, BH_HANDLE_GFX);
    if (found != NULL && (found->kind == BH_GFX_TEXTURE || found->kind == BH_GFX_TARGET)) {
        bh_gfx_object_destroy_locked((BhGfxObject *)bh_handle_take(object, BH_HANDLE_GFX));
    }
    bh_gfx_unlock();
}

static BhConverter *bh_converter_create_locked(uint32_t width, uint32_t height) {
    BhConverter *converter = (BhConverter *)calloc(1, sizeof(BhConverter));
    if (converter == NULL) {
        return NULL;
    }
    D3D11_VIDEO_PROCESSOR_CONTENT_DESC content = {0};
    content.InputFrameFormat = D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE;
    content.InputWidth = width;
    content.InputHeight = height;
    content.OutputWidth = width;
    content.OutputHeight = height;
    content.Usage = D3D11_VIDEO_USAGE_OPTIMAL_SPEED;
    HRESULT result = ID3D11VideoDevice_CreateVideoProcessorEnumerator(g_gfx.video_device, &content, &converter->enumerator);
    if (SUCCEEDED(result)) {
        result = ID3D11VideoDevice_CreateVideoProcessor(g_gfx.video_device, converter->enumerator, 0, &converter->processor);
    }
    if (FAILED(result)) {
        bh_win_fail("video processor", result);
        bh_converter_destroy(converter);
        return NULL;
    }
    D3D11_VIDEO_PROCESSOR_COLOR_SPACE rgb = {0};
    rgb.Nominal_Range = D3D11_VIDEO_PROCESSOR_NOMINAL_RANGE_0_255;
    D3D11_VIDEO_PROCESSOR_COLOR_SPACE bt709_limited = {0};
    bt709_limited.YCbCr_Matrix = 1;
    bt709_limited.Nominal_Range = D3D11_VIDEO_PROCESSOR_NOMINAL_RANGE_16_235;
    ID3D11VideoContext_VideoProcessorSetStreamColorSpace(g_gfx.video_context, converter->processor, 0, &rgb);
    ID3D11VideoContext_VideoProcessorSetOutputColorSpace(g_gfx.video_context, converter->processor, &bt709_limited);
    ID3D11VideoContext_VideoProcessorSetStreamFrameFormat(g_gfx.video_context, converter->processor, 0,
                                                          D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE);
    ID3D11VideoContext_VideoProcessorSetStreamAutoProcessingMode(g_gfx.video_context, converter->processor, 0, FALSE);
    return converter;
}

static ID3D11VideoProcessorOutputView *bh_converter_output_locked(BhConverter *converter, ID3D11Texture2D *texture, uint32_t slice) {
    for (uint32_t i = 0; i < converter->output_count; ++i) {
        if (converter->outputs[i].texture == texture && converter->outputs[i].slice == slice) {
            return converter->outputs[i].view;
        }
    }
    if (converter->output_count == BH_OUTPUT_VIEWS) {
        for (uint32_t i = 0; i < converter->output_count; ++i) {
            BH_RELEASE(converter->outputs[i].view);
        }
        converter->output_count = 0u;
    }
    D3D11_TEXTURE2D_DESC texture_desc;
    ID3D11Texture2D_GetDesc(texture, &texture_desc);
    D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC desc = {0};
    if (texture_desc.ArraySize > 1) {
        desc.ViewDimension = D3D11_VPOV_DIMENSION_TEXTURE2DARRAY;
        desc.Texture2DArray.FirstArraySlice = slice;
        desc.Texture2DArray.ArraySize = 1;
    } else {
        desc.ViewDimension = D3D11_VPOV_DIMENSION_TEXTURE2D;
    }
    ID3D11VideoProcessorOutputView *view = NULL;
    HRESULT result = ID3D11VideoDevice_CreateVideoProcessorOutputView(g_gfx.video_device, (ID3D11Resource *)texture,
                                                                      converter->enumerator, &desc, &view);
    if (FAILED(result)) {
        bh_win_fail("NV12 output view", result);
        return NULL;
    }
    BhOutputView *slot = &converter->outputs[converter->output_count++];
    slot->texture = texture;
    slot->slice = slice;
    slot->view = view;
    return view;
}

static BhConverter *bh_gfx_converter_locked(BhGfxObject *target) {
    if (target->converter == NULL) {
        target->converter = bh_converter_create_locked(target->width, target->height);
    }
    return target->converter;
}

static ID3D11VideoProcessorInputView *bh_gfx_video_input_locked(BhGfxObject *source, const BhConverter *converter) {
    if (source->video_enumerator == converter->enumerator) {
        return source->video_input;
    }
    bh_gfx_drop_video_input_locked(source);
    source->video_enumerator = converter->enumerator;
    ID3D11VideoProcessorEnumerator_AddRef(source->video_enumerator);
    D3D11_TEXTURE2D_DESC desc;
    ID3D11Texture2D_GetDesc(source->texture, &desc);
    UINT support = 0u;
    if (desc.Format != DXGI_FORMAT_B8G8R8A8_UNORM &&
        (FAILED(ID3D11VideoProcessorEnumerator_CheckVideoProcessorFormat(converter->enumerator, desc.Format, &support)) ||
         (support & D3D11_VIDEO_PROCESSOR_FORMAT_SUPPORT_INPUT) == 0u)) {
        return NULL;
    }
    D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC input = {0};
    input.ViewDimension = D3D11_VPIV_DIMENSION_TEXTURE2D;
    if (FAILED(ID3D11VideoDevice_CreateVideoProcessorInputView(g_gfx.video_device, (ID3D11Resource *)source->texture,
                                                               converter->enumerator, &input, &source->video_input))) {
        source->video_input = NULL;
    }
    return source->video_input;
}

static bool bh_gfx_covers_target(const BhDrawItem *item, uint32_t width, uint32_t height) {
    bool identity = item->xform[0] == 1.0f && item->xform[1] == 0.0f && item->xform[2] == 0.0f && item->xform[3] == 1.0f &&
                    item->xform[4] == 0.0f && item->xform[5] == 0.0f;
    bool from_origin = item->uv[0] == 0.0f && item->uv[1] == 0.0f;
    bool whole_source = from_origin && ((item->uv[2] == 0.0f && item->uv[3] == 0.0f) || (item->uv[2] == 1.0f && item->uv[3] == 1.0f));
    bool unclipped = item->scissor[2] == 0u || item->scissor[3] == 0u ||
                     (item->scissor[0] == 0u && item->scissor[1] == 0u && item->scissor[2] >= width && item->scissor[3] >= height);
    return identity && whole_source && unclipped;
}

static BhGfxObject *bh_gfx_passthrough_locked(BhGfxObject *target, const BhTargetPass *pass, const BhDrawItem *items) {
    const BhDrawItem *item = pass->item_count == 1u ? &items[pass->first_item] : NULL;
    if (item == NULL || (item->effect != BH_EFFECT_DEFAULT && item->effect != BH_EFFECT_TEXTURE) || item->blend != 0u ||
        item->opacity != 1.0f || item->uniform_len != 0u || !bh_gfx_covers_target(item, target->width, target->height)) {
        return NULL;
    }
    BhGfxObject *canvas = (BhGfxObject *)bh_handle_get(item->texture, BH_HANDLE_GFX);
    if (canvas == NULL || canvas->kind != BH_GFX_TARGET || !canvas->opaque || canvas->width != target->width ||
        canvas->height != target->height) {
        return NULL;
    }
    const BhConverter *converter = bh_gfx_converter_locked(target);
    return converter != NULL && bh_gfx_video_input_locked(canvas, converter) != NULL ? canvas : NULL;
}

static void bh_nv12_share_drop(BhNv12Share *share) {
    BH_RELEASE(share->texture);
    BH_RELEASE(share->sample);
    memset(share, 0, sizeof(*share));
}

static bool bh_nv12_share_matches(const BhNv12Share *share, const BhGfxObject *target, const BhTargetPass *pass,
                                  const BhDrawItem *items) {
    const BhTargetPass *first = share->pass;
    if (first == NULL || share->width != target->width || share->height != target->height || first->load != 1u ||
        pass->load != 1u || first->item_count != pass->item_count || memcmp(first->clear, pass->clear, sizeof(pass->clear)) != 0) {
        return false;
    }
    for (uint32_t i = 0; i < pass->item_count; ++i) {
        const BhDrawItem *item = &items[pass->first_item + i];
        if (memcmp(item, &items[first->first_item + i], sizeof(*item)) != 0 || item->texture == first->target ||
            item->texture == pass->target || item->aux_texture == first->target || item->aux_texture == pass->target) {
            return false;
        }
    }
    return true;
}

static bool bh_nv12_copyable(const D3D11_TEXTURE2D_DESC *from, uint32_t from_slice, const D3D11_TEXTURE2D_DESC *to,
                             uint32_t to_slice) {
    bool same_layout = from->Width == to->Width && from->Height == to->Height && from->Format == to->Format &&
                       from->MipLevels == to->MipLevels;
    bool single_sampled = from->SampleDesc.Count == 1u && from->SampleDesc.Quality == 0u && to->SampleDesc.Count == 1u &&
                          to->SampleDesc.Quality == 0u;
    return same_layout && single_sampled && from_slice < from->ArraySize && to_slice < to->ArraySize;
}

static bool bh_nv12_share_copy_locked(const BhNv12Share *share, ID3D11Texture2D *texture, uint32_t slice) {
    D3D11_TEXTURE2D_DESC from;
    D3D11_TEXTURE2D_DESC to;
    ID3D11Texture2D_GetDesc(share->texture, &from);
    ID3D11Texture2D_GetDesc(texture, &to);
    if (!bh_nv12_copyable(&from, share->slice, &to, slice)) {
        return false;
    }
    ID3D11DeviceContext_CopySubresourceRegion(g_gfx.context, (ID3D11Resource *)texture, slice * to.MipLevels, 0, 0, 0,
                                              (ID3D11Resource *)share->texture, share->slice * from.MipLevels, NULL);
    return true;
}

static void bh_gfx_commit_locked(const BhGfxObject *target, IMFSample *sample, const BhTargetPass *pass) {
    bh_counter_add(&g_counters.skipped,
                   bh_venc_commit_surface(target->encoder, sample, pass->pts_ns, (pass->flags & BH_PASS_KEYFRAME) != 0u));
}

static bool bh_gfx_encode_shared_locked(const BhGfxObject *target, const BhTargetPass *pass, const BhNv12Share *share) {
    ID3D11Texture2D *nv12 = NULL;
    uint32_t slice = 0u;
    IMFSample *sample = bh_venc_acquire_surface(target->encoder, &nv12, &slice);
    if (sample == NULL) {
        bh_counter_add(&g_counters.skipped, 1u);
        return true;
    }
    bool copied = bh_nv12_share_copy_locked(share, nv12, slice);
    ID3D11Texture2D_Release(nv12);
    if (copied) {
        bh_gfx_commit_locked(target, sample, pass);
    } else {
        bh_venc_discard_surface(sample);
    }
    return copied;
}

static bool bh_gfx_encode_locked(BhGfxObject *target, BhGfxObject *picture, const BhTargetPass *pass, BhNv12Share *share) {
    BhConverter *converter = bh_gfx_converter_locked(target);
    if (converter == NULL) {
        return false;
    }
    ID3D11VideoProcessorInputView *input = bh_gfx_video_input_locked(picture, converter);
    if (input == NULL) {
        bh_common_set_error("the video processor refused the encoder picture");
        return false;
    }
    ID3D11Texture2D *nv12 = NULL;
    uint32_t slice = 0u;
    IMFSample *sample = bh_venc_acquire_surface(target->encoder, &nv12, &slice);
    if (sample == NULL) {
        bh_counter_add(&g_counters.skipped, 1u);
        return true;
    }
    ID3D11VideoProcessorOutputView *output = bh_converter_output_locked(converter, nv12, slice);
    HRESULT result = E_FAIL;
    if (output != NULL) {
        D3D11_VIDEO_PROCESSOR_STREAM stream = {0};
        stream.Enable = TRUE;
        stream.pInputSurface = input;
        result = ID3D11VideoContext_VideoProcessorBlt(g_gfx.video_context, converter->processor, output, 0, 1, &stream);
    }
    if (FAILED(result)) {
        ID3D11Texture2D_Release(nv12);
        bh_venc_discard_surface(sample);
        if (output != NULL) {
            bh_win_fail("VideoProcessorBlt", result);
        }
        return false;
    }
    bh_nv12_share_drop(share);
    IMFSample_AddRef(sample);
    *share = (BhNv12Share){pass, target->width, target->height, sample, nv12, slice};
    bh_gfx_commit_locked(target, sample, pass);
    return true;
}

static bool bh_gfx_realize_target_locked(BhGfxObject *target) {
    if (target->target_view != NULL) {
        return true;
    }
    if (FAILED(bh_gfx_create_texture_locked(target, DXGI_FORMAT_B8G8R8A8_UNORM, NULL))) {
        return false;
    }
    target->bytes = (uint64_t)target->width * target->height * 4u;
    bh_counter_add(&g_counters.texture_bytes, target->bytes);
    return true;
}

static uint32_t bh_gfx_alpha_mode(uint32_t source_flags, bool keeps_straight) {
    if ((source_flags & BH_TEXTURE_OPAQUE) != 0u) {
        return BH_SHADER_OPAQUE | BH_SHADER_PREMULTIPLIED;
    }
    if ((source_flags & BH_TEXTURE_PREMULTIPLIED) != 0u) {
        return BH_SHADER_PREMULTIPLIED | (keeps_straight ? BH_SHADER_STRAIGHTEN : 0u);
    }
    return keeps_straight ? BH_SHADER_PREMULTIPLIED : 0u;
}

static bool bh_gfx_draw_item_locked(const BhDrawItem *item, const BhGfxObject *source, uint32_t width, uint32_t height,
                                    bool keeps_straight, const uint8_t *uniforms, size_t n_uniforms) {
    bool is_solid = item->effect == BH_EFFECT_SOLID;
    float src_w = is_solid ? (float)width : (float)source->width;
    float src_h = is_solid ? (float)height : (float)source->height;
    bool full_uv = item->uv[0] == 0.0f && item->uv[1] == 0.0f && item->uv[2] == 0.0f && item->uv[3] == 0.0f;
    float left = full_uv ? 0.0f : item->uv[0];
    float top = full_uv ? 0.0f : item->uv[1];
    float right = full_uv ? 1.0f : item->uv[2];
    float bottom = full_uv ? 1.0f : item->uv[3];
    float span_w = is_solid ? src_w : src_w * (right - left);
    float span_h = is_solid ? src_h : src_h * (bottom - top);
    D3D11_MAPPED_SUBRESOURCE mapped;
    if (FAILED(ID3D11DeviceContext_Map(g_gfx.context, (ID3D11Resource *)g_gfx.constants, 0, D3D11_MAP_WRITE_DISCARD, 0, &mapped))) {
        return false;
    }
    BhItemConstants *constants = (BhItemConstants *)mapped.pData;
    memset(constants, 0, sizeof(*constants));
    constants->row_x[0] = item->xform[0] * span_w;
    constants->row_x[1] = item->xform[2] * span_h;
    constants->row_x[2] = item->xform[4];
    constants->row_y[0] = item->xform[1] * span_w;
    constants->row_y[1] = item->xform[3] * span_h;
    constants->row_y[2] = item->xform[5];
    constants->target_width = (float)width;
    constants->target_height = (float)height;
    constants->opacity = item->opacity;
    if (is_solid) {
        constants->mode = BH_SHADER_SOLID | bh_gfx_alpha_mode(0u, keeps_straight);
        if (uniforms != NULL && item->uniform_len >= 4u && (uint64_t)item->uniform_off + 4u <= n_uniforms) {
            const uint8_t *rgba = uniforms + item->uniform_off;
            constants->solid_color[0] = (float)rgba[0] / 255.0f;
            constants->solid_color[1] = (float)rgba[1] / 255.0f;
            constants->solid_color[2] = (float)rgba[2] / 255.0f;
            constants->solid_color[3] = (float)rgba[3] / 255.0f;
        } else {
            constants->solid_color[3] = 1.0f;
        }
    } else {
        constants->mode = bh_gfx_alpha_mode(source->flags, keeps_straight);
    }
    bool flip = !is_solid && (source->flags & BH_TEXTURE_FLIP_Y) != 0u;
    constants->uv[0] = left;
    constants->uv[1] = flip ? 1.0f - top : top;
    constants->uv[2] = right;
    constants->uv[3] = flip ? 1.0f - bottom : bottom;
    ID3D11DeviceContext_Unmap(g_gfx.context, (ID3D11Resource *)g_gfx.constants, 0);

    D3D11_RECT scissor = {0, 0, (LONG)width, (LONG)height};
    if (item->scissor[2] != 0u && item->scissor[3] != 0u) {
        scissor.left = (LONG)item->scissor[0];
        scissor.top = (LONG)item->scissor[1];
        scissor.right = (LONG)(item->scissor[0] + item->scissor[2]);
        scissor.bottom = (LONG)(item->scissor[1] + item->scissor[3]);
    }
    ID3D11DeviceContext_RSSetScissorRects(g_gfx.context, 1, &scissor);
    uint32_t blend = item->blend < BH_BLEND_MODES ? item->blend : 0u;
    ID3D11DeviceContext_OMSetBlendState(g_gfx.context, g_gfx.blend_states[blend], NULL, 0xffffffffu);
    ID3D11SamplerState *sampler = item->sampler == 0u ? g_gfx.point_sampler : g_gfx.linear_sampler;
    ID3D11DeviceContext_PSSetSamplers(g_gfx.context, 0, 1, &sampler);
    ID3D11ShaderResourceView *view = is_solid ? NULL : source->shader_view;
    ID3D11DeviceContext_PSSetShaderResources(g_gfx.context, 0, 1, &view);
    ID3D11DeviceContext_Draw(g_gfx.context, 4, 0);
    return true;
}

static BhScratch *bh_gfx_scratch_locked(uint32_t width, uint32_t height) {
    BhScratch *chosen = &g_gfx.scratch[0];
    for (uint32_t i = 0; i < BH_SCRATCH_SLOTS; ++i) {
        BhScratch *candidate = &g_gfx.scratch[i];
        if (candidate->width == width && candidate->height == height) {
            candidate->used_at = g_gfx.submit_clock;
            return candidate;
        }
        if (candidate->used_at < chosen->used_at) {
            chosen = candidate;
        }
    }
    bh_gfx_scratch_destroy_locked(chosen);
    D3D11_TEXTURE2D_DESC desc = {0};
    desc.Width = width;
    desc.Height = height;
    desc.MipLevels = 1;
    desc.ArraySize = 1;
    desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    desc.SampleDesc.Count = 1;
    desc.Usage = D3D11_USAGE_DEFAULT;
    desc.BindFlags = D3D11_BIND_SHADER_RESOURCE | D3D11_BIND_RENDER_TARGET;
    HRESULT result = S_OK;
    for (uint32_t i = 0; i < 2u && SUCCEEDED(result); ++i) {
        result = ID3D11Device_CreateTexture2D(g_gfx.device, &desc, NULL, &chosen->textures[i]);
        if (SUCCEEDED(result)) {
            result = ID3D11Device_CreateShaderResourceView(g_gfx.device, (ID3D11Resource *)chosen->textures[i], NULL,
                                                           &chosen->views[i]);
        }
        if (SUCCEEDED(result)) {
            result = ID3D11Device_CreateRenderTargetView(g_gfx.device, (ID3D11Resource *)chosen->textures[i], NULL,
                                                         &chosen->targets[i]);
        }
    }
    chosen->width = width;
    chosen->height = height;
    if (chosen->textures[BH_SCRATCH_INPUT] != NULL) {
        bh_counter_add(&g_counters.texture_bytes, (uint64_t)width * height * 8u);
    }
    if (FAILED(result)) {
        bh_win_fail("effect scratch texture", result);
        bh_gfx_scratch_destroy_locked(chosen);
        return NULL;
    }
    chosen->used_at = g_gfx.submit_clock;
    return chosen;
}

static void bh_gfx_trim_scratch_locked(void) {
    for (uint32_t i = 0; i < BH_SCRATCH_SLOTS; ++i) {
        BhScratch *scratch = &g_gfx.scratch[i];
        if (scratch->width != 0u && g_gfx.submit_clock - scratch->used_at > BH_SCRATCH_IDLE_SUBMITS) {
            bh_gfx_scratch_destroy_locked(scratch);
        }
    }
}

static bool bh_gfx_cover_target_locked(ID3D11RenderTargetView *view, uint32_t width, uint32_t height, uint32_t mode, bool flip) {
    D3D11_MAPPED_SUBRESOURCE mapped;
    if (FAILED(ID3D11DeviceContext_Map(g_gfx.context, (ID3D11Resource *)g_gfx.constants, 0, D3D11_MAP_WRITE_DISCARD, 0, &mapped))) {
        return false;
    }
    BhItemConstants *constants = (BhItemConstants *)mapped.pData;
    memset(constants, 0, sizeof(*constants));
    constants->row_x[0] = (float)width;
    constants->row_y[1] = (float)height;
    constants->target_width = (float)width;
    constants->target_height = (float)height;
    constants->opacity = 1.0f;
    constants->mode = mode;
    constants->uv[1] = flip ? 1.0f : 0.0f;
    constants->uv[2] = 1.0f;
    constants->uv[3] = flip ? 0.0f : 1.0f;
    ID3D11DeviceContext_Unmap(g_gfx.context, (ID3D11Resource *)g_gfx.constants, 0);
    D3D11_VIEWPORT viewport = {0.0f, 0.0f, (float)width, (float)height, 0.0f, 1.0f};
    D3D11_RECT scissor = {0, 0, (LONG)width, (LONG)height};
    ID3D11ShaderResourceView *no_views[BH_EFFECT_TEXTURE_LIMIT] = {NULL, NULL};
    ID3D11DeviceContext_PSSetShaderResources(g_gfx.context, 0, BH_EFFECT_TEXTURE_LIMIT, no_views);
    ID3D11DeviceContext_OMSetRenderTargets(g_gfx.context, 1, &view, NULL);
    ID3D11DeviceContext_RSSetViewports(g_gfx.context, 1, &viewport);
    ID3D11DeviceContext_RSSetScissorRects(g_gfx.context, 1, &scissor);
    ID3D11DeviceContext_OMSetBlendState(g_gfx.context, NULL, NULL, 0xffffffffu);
    return true;
}

static bool bh_gfx_load_uniforms_locked(const BhEffect *effect, const BhDrawItem *item, const uint8_t *uniforms) {
    if (effect->uniforms == NULL) {
        return true;
    }
    D3D11_MAPPED_SUBRESOURCE mapped;
    if (FAILED(ID3D11DeviceContext_Map(g_gfx.context, (ID3D11Resource *)effect->uniforms, 0, D3D11_MAP_WRITE_DISCARD, 0, &mapped))) {
        return false;
    }
    memset(mapped.pData, 0, effect->uniform_capacity);
    if (item->uniform_len != 0u) {
        size_t wanted = item->uniform_len < effect->uniform_capacity ? item->uniform_len : effect->uniform_capacity;
        memcpy(mapped.pData, uniforms + item->uniform_off, wanted);
    }
    ID3D11DeviceContext_Unmap(g_gfx.context, (ID3D11Resource *)effect->uniforms, 0);
    return true;
}

static bool bh_gfx_draw_effect_locked(const BhEffect *effect, const BhDrawItem *item, const BhGfxObject *source,
                                      const BhGfxObject *aux, ID3D11RenderTargetView *view, uint32_t width, uint32_t height,
                                      bool keeps_straight, const uint8_t *uniforms, size_t n_uniforms) {
    uint32_t source_width = source != NULL ? source->width : width;
    uint32_t source_height = source != NULL ? source->height : height;
    uint32_t source_flags = source != NULL ? source->flags : 0u;
    BhScratch *scratch = bh_gfx_scratch_locked(source_width, source_height);
    if (scratch == NULL) {
        return false;
    }
    ID3D11ShaderResourceView *views[BH_EFFECT_TEXTURE_LIMIT] = {source != NULL ? source->shader_view : NULL,
                                                                aux != NULL ? aux->shader_view : NULL};
    if ((source_flags & (BH_TEXTURE_PREMULTIPLIED | BH_TEXTURE_OPAQUE | BH_TEXTURE_FLIP_Y)) != 0u) {
        if (!bh_gfx_cover_target_locked(scratch->targets[BH_SCRATCH_INPUT], source_width, source_height,
                                        bh_gfx_alpha_mode(source_flags, true), (source_flags & BH_TEXTURE_FLIP_Y) != 0u)) {
            return false;
        }
        ID3D11DeviceContext_PSSetSamplers(g_gfx.context, 0, 1, &g_gfx.point_sampler);
        ID3D11DeviceContext_PSSetShaderResources(g_gfx.context, 0, 1, &views[0]);
        ID3D11DeviceContext_Draw(g_gfx.context, 4, 0);
        views[0] = scratch->views[BH_SCRATCH_INPUT];
    }
    if (!bh_gfx_cover_target_locked(scratch->targets[BH_SCRATCH_OUTPUT], source_width, source_height, 0u, false) ||
        !bh_gfx_load_uniforms_locked(effect, item, uniforms)) {
        return false;
    }
    ID3D11SamplerState *sampler = item->sampler == 0u ? g_gfx.point_sampler : g_gfx.linear_sampler;
    ID3D11SamplerState *samplers[BH_EFFECT_TEXTURE_LIMIT] = {sampler, sampler};
    ID3D11DeviceContext_PSSetSamplers(g_gfx.context, 0, BH_EFFECT_TEXTURE_LIMIT, samplers);
    ID3D11DeviceContext_PSSetShader(g_gfx.context, effect->shader, NULL, 0);
    ID3D11DeviceContext_PSSetConstantBuffers(g_gfx.context, 1, 1, &effect->uniforms);
    ID3D11DeviceContext_PSSetShaderResources(g_gfx.context, 0, BH_EFFECT_TEXTURE_LIMIT, views);
    ID3D11DeviceContext_Draw(g_gfx.context, 4, 0);
    ID3D11DeviceContext_PSSetShader(g_gfx.context, g_gfx.pixel_shader, NULL, 0);

    ID3D11ShaderResourceView *no_views[BH_EFFECT_TEXTURE_LIMIT] = {NULL, NULL};
    ID3D11DeviceContext_PSSetShaderResources(g_gfx.context, 0, BH_EFFECT_TEXTURE_LIMIT, no_views);
    D3D11_VIEWPORT viewport = {0.0f, 0.0f, (float)width, (float)height, 0.0f, 1.0f};
    ID3D11DeviceContext_OMSetRenderTargets(g_gfx.context, 1, &view, NULL);
    ID3D11DeviceContext_RSSetViewports(g_gfx.context, 1, &viewport);
    BhGfxObject filtered = {0};
    filtered.shader_view = scratch->views[BH_SCRATCH_OUTPUT];
    filtered.width = source_width;
    filtered.height = source_height;
    BhDrawItem composite = *item;
    composite.effect = BH_EFFECT_TEXTURE;
    return bh_gfx_draw_item_locked(&composite, &filtered, width, height, keeps_straight, uniforms, n_uniforms);
}

static void bh_gfx_unbind_locked(void) {
    ID3D11ShaderResourceView *no_view = NULL;
    ID3D11DeviceContext_PSSetShaderResources(g_gfx.context, 0, 1, &no_view);
    ID3D11DeviceContext_OMSetRenderTargets(g_gfx.context, 0, NULL, NULL);
}

static void bh_gfx_bind_pipeline_locked(void) {
    ID3D11DeviceContext_ClearState(g_gfx.context);
    ID3D11DeviceContext_IASetPrimitiveTopology(g_gfx.context, D3D11_PRIMITIVE_TOPOLOGY_TRIANGLESTRIP);
    ID3D11DeviceContext_VSSetShader(g_gfx.context, g_gfx.vertex_shader, NULL, 0);
    ID3D11DeviceContext_VSSetConstantBuffers(g_gfx.context, 0, 1, &g_gfx.constants);
    ID3D11DeviceContext_PSSetShader(g_gfx.context, g_gfx.pixel_shader, NULL, 0);
    ID3D11DeviceContext_PSSetConstantBuffers(g_gfx.context, 0, 1, &g_gfx.constants);
    ID3D11DeviceContext_RSSetState(g_gfx.context, g_gfx.rasterizer);
}

static bool bh_gfx_reject(const char *message) {
    bh_common_set_error(message);
    return false;
}

static bool bh_gfx_pass_locked(const BhTargetPass *pass, const BhDrawItem *items, size_t n_items,
                               const uint8_t *uniforms, size_t n_uniforms,
                               BhPreview **presents, uint32_t *present_count, BhNv12Share *share) {
    BhGfxObject *target = (BhGfxObject *)bh_handle_get(pass->target, BH_HANDLE_GFX);
    if (target == NULL || target->kind == BH_GFX_TEXTURE) {
        return bh_gfx_reject("pass target is not a render target");
    }
    if ((uint64_t)pass->first_item + pass->item_count > n_items) {
        return bh_gfx_reject("pass item range is out of bounds");
    }
    bool encodes = target->kind == BH_GFX_ENCODER_TARGET;
    if (pass->convert != BH_CONVERT_NONE && !(encodes && pass->convert == BH_CONVERT_NV12)) {
        return bh_gfx_reject("only NV12 conversion on encoder targets is supported");
    }
    if (encodes && (pass->flags & BH_PASS_ENCODE) != 0u) {
        if (bh_nv12_share_matches(share, target, pass, items) && bh_gfx_encode_shared_locked(target, pass, share)) {
            return true;
        }
        BhGfxObject *canvas = bh_gfx_passthrough_locked(target, pass, items);
        if (canvas != NULL) {
            return bh_gfx_encode_locked(target, canvas, pass, share);
        }
    } else {
        bh_nv12_share_drop(share);
    }
    if (encodes && !bh_gfx_realize_target_locked(target)) {
        return false;
    }
    ID3D11RenderTargetView *view = target->target_view;
    uint32_t width = target->width;
    uint32_t height = target->height;
    if (target->kind == BH_GFX_PREVIEW && !bh_preview_begin_locked(target->preview, &view, &width, &height)) {
        return true;
    }
    D3D11_VIEWPORT viewport = {0.0f, 0.0f, (float)width, (float)height, 0.0f, 1.0f};
    ID3D11DeviceContext_OMSetRenderTargets(g_gfx.context, 1, &view, NULL);
    ID3D11DeviceContext_RSSetViewports(g_gfx.context, 1, &viewport);
    if (pass->load == 1u) {
        ID3D11DeviceContext_ClearRenderTargetView(g_gfx.context, view, pass->clear);
        target->opaque = pass->clear[3] >= 1.0f;
    }
    bool keeps_straight = target->kind == BH_GFX_TARGET && (target->flags & BH_TEXTURE_PREMULTIPLIED) == 0u;
    bool ok = true;
    for (uint32_t i = 0; i < pass->item_count && ok; ++i) {
        const BhDrawItem *item = &items[pass->first_item + i];
        if (item->uniform_len != 0u && (uniforms == NULL || (uint64_t)item->uniform_off + item->uniform_len > n_uniforms)) {
            ok = bh_gfx_reject("item uniform range is out of bounds");
        } else if (item->effect == BH_EFFECT_SOLID) {
            ok = bh_gfx_draw_item_locked(item, NULL, width, height, keeps_straight, uniforms, n_uniforms);
        } else if (item->effect == BH_EFFECT_DEFAULT || item->effect == BH_EFFECT_TEXTURE) {
            const BhGfxObject *source = (const BhGfxObject *)bh_handle_get(item->texture, BH_HANDLE_GFX);
            if (source != NULL && source != target && source->shader_view != NULL) {
                ok = bh_gfx_draw_item_locked(item, source, width, height, keeps_straight, uniforms, n_uniforms);
            }
        } else {
            const BhEffect *effect = bh_gfx_effect_find_locked(item->effect);
            const BhGfxObject *source = (const BhGfxObject *)bh_handle_get(item->texture, BH_HANDLE_GFX);
            const BhGfxObject *aux = (const BhGfxObject *)bh_handle_get(item->aux_texture, BH_HANDLE_GFX);
            if (effect == NULL) {
                ok = bh_gfx_reject("unknown effect");
            } else if (item->texture == 0u || (source != NULL && source != target && source->shader_view != NULL)) {
                ok = bh_gfx_draw_effect_locked(effect, item, source, aux != target ? aux : NULL, view, width, height,
                                               keeps_straight, uniforms, n_uniforms);
            }
        }
    }
    bh_gfx_unbind_locked();
    if (ok && target->kind != BH_GFX_PREVIEW && target->kind != BH_GFX_ENCODER_TARGET &&
        (pass->flags & BH_PASS_PROBE_TEXEL) != 0u) {
        uint32_t texel = 0u;
        ok = bh_gfx_read_texels(pass->target, pass->reserved & 0xffffu, pass->reserved >> 16, 1u, 1u, &texel);
        if (ok) {
            bh_win_event(BH_EV_TEXEL_PROBE, 0u, pass->target, texel);
        }
    }
    if (ok && target->kind == BH_GFX_VCAM) {
        bh_vcam_frame_locked(target->vcam, target->texture, pass->pts_ns);
    }
    if (ok && encodes && (pass->flags & BH_PASS_ENCODE) != 0u) {
        ok = bh_gfx_encode_locked(target, target, pass, share);
    }
    if (ok && target->kind == BH_GFX_PREVIEW && (pass->flags & BH_PASS_PRESENT) != 0u && *present_count < BH_MAX_PRESENTS) {
        presents[(*present_count)++] = target->preview;
    }
    return ok;
}

static void bh_gfx_collect_timings_locked(void) {
    for (uint32_t i = 0; i < BH_QUERY_SLOTS; ++i) {
        BhTimingQuery *query = &g_gfx.queries[i];
        if (!query->pending) {
            continue;
        }
        D3D11_QUERY_DATA_TIMESTAMP_DISJOINT disjoint;
        UINT64 begin = 0;
        UINT64 end = 0;
        UINT flags = D3D11_ASYNC_GETDATA_DONOTFLUSH;
        if (ID3D11DeviceContext_GetData(g_gfx.context, (ID3D11Asynchronous *)query->disjoint, &disjoint, sizeof(disjoint), flags) != S_OK ||
            ID3D11DeviceContext_GetData(g_gfx.context, (ID3D11Asynchronous *)query->begin, &begin, sizeof(begin), flags) != S_OK ||
            ID3D11DeviceContext_GetData(g_gfx.context, (ID3D11Asynchronous *)query->end, &end, sizeof(end), flags) != S_OK) {
            continue;
        }
        query->pending = false;
        if (!disjoint.Disjoint && disjoint.Frequency != 0 && end > begin) {
            g_gfx.timing_samples[g_gfx.timing_count % BH_TIMING_SAMPLES] =
                (uint64_t)((double)(end - begin) * 1.0e9 / (double)disjoint.Frequency);
            g_gfx.timing_count += 1u;
        }
    }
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
    if (head == NULL || head->abi != BH_ABI_VERSION) {
        bh_common_set_error("invalid frame plan ABI");
        return 0u;
    }
    if (n_passes == 0u) {
        return bh_counter_add(&g_counters.frames, 1u);
    }
    if (passes == NULL || (items == NULL && n_items != 0u)) {
        bh_common_set_error("frame plan slices are missing");
        return 0u;
    }
    if (!bh_gfx_ensure_device()) {
        return 0u;
    }
    bh_gfx_lock();
    if (g_gfx.device == NULL) {
        bh_gfx_unlock();
        bh_common_set_error("GPU device is shut down");
        return 0u;
    }
    bh_gfx_collect_timings_locked();
    BhTimingQuery *query = &g_gfx.queries[g_gfx.next_query];
    bool timed = !query->pending;
    if (timed) {
        ID3D11DeviceContext_Begin(g_gfx.context, (ID3D11Asynchronous *)query->disjoint);
    }
    g_gfx.submit_clock += 1u;
    bh_gfx_bind_pipeline_locked();
    if (timed) {
        ID3D11DeviceContext_End(g_gfx.context, (ID3D11Asynchronous *)query->begin);
    }
    BhPreview *presents[BH_MAX_PRESENTS];
    uint32_t present_count = 0u;
    BhNv12Share share = {0};
    bool ok = true;
    for (size_t i = 0; i < n_passes && ok; ++i) {
        ok = bh_gfx_pass_locked(&passes[i], items, n_items, uniforms, n_uniforms, presents, &present_count, &share);
    }
    bh_nv12_share_drop(&share);
    bh_gfx_trim_scratch_locked();
    if (timed) {
        ID3D11DeviceContext_End(g_gfx.context, (ID3D11Asynchronous *)query->end);
        ID3D11DeviceContext_End(g_gfx.context, (ID3D11Asynchronous *)query->disjoint);
        query->pending = true;
        g_gfx.next_query = (g_gfx.next_query + 1u) % BH_QUERY_SLOTS;
    }
    for (uint32_t i = 0; i < present_count; ++i) {
        if (!bh_preview_present_locked(presents[i])) {
            bh_counter_add(&g_counters.skipped, 1u);
        }
    }
    ID3D11DeviceContext_Flush(g_gfx.context);
    HRESULT removed = ID3D11Device_GetDeviceRemovedReason(g_gfx.device);
    if (FAILED(removed)) {
        bh_encoders_forget_caps();
        bh_win_event(BH_EV_GPU_LOST, (uint32_t)removed, 0u, 0u);
        bh_win_fail("GPU device", removed);
        ok = false;
    }
    uint64_t fence = 0u;
    if (ok) {
        fence = bh_counter_add(&g_counters.frames, 1u);
        if (head->deadline_ns != 0u && bh_now_ns() > head->deadline_ns) {
            bh_counter_add(&g_counters.late, 1u);
        }
    }
    bh_gfx_unlock();
    return fence;
}

static int bh_compare_u64(const void *left, const void *right) {
    uint64_t a = *(const uint64_t *)left;
    uint64_t b = *(const uint64_t *)right;
    return a < b ? -1 : a > b ? 1 : 0;
}

static void bh_percentiles_refresh(uint64_t now_ns) {
    uint64_t sorted[BH_TIMING_SAMPLES];
    bh_gfx_lock();
    if (g_gfx.context != NULL) {
        bh_gfx_collect_timings_locked();
    }
    size_t count = g_gfx.timing_count < BH_TIMING_SAMPLES ? (size_t)g_gfx.timing_count : BH_TIMING_SAMPLES;
    memcpy(sorted, g_gfx.timing_samples, count * sizeof(uint64_t));
    bh_gfx_unlock();
    qsort(sorted, count, sizeof(uint64_t), bh_compare_u64);
    bh_percentiles_store(count, now_ns, count > 0u ? sorted[(count - 1u) / 2u] : 0u,
                         count > 0u ? sorted[(count - 1u) * 99u / 100u] : 0u);
}

uint64_t bh_gfx_lost_frames(void) {
    return 0u;
}

uint32_t bh_gfx_stats(BhGfxStats *out) {
    if (out == NULL) {
        return 0u;
    }
    memset(out, 0, sizeof(*out));
    uint64_t now_ns = bh_now_ns();
    AcquireSRWLockShared(&g_percentiles.lock);
    bool stale = g_percentiles.count < BH_PERCENTILE_MIN_SAMPLES ||
                 now_ns - g_percentiles.sorted_at_ns >= BH_PERCENTILE_REFRESH_NS;
    ReleaseSRWLockShared(&g_percentiles.lock);
    if (stale) {
        bh_percentiles_refresh(now_ns);
    }
    out->frames = bh_counter_read(&g_counters.frames);
    out->skipped = bh_counter_read(&g_counters.skipped);
    out->late = bh_counter_read(&g_counters.late);
    out->texture_bytes = bh_counter_read(&g_counters.texture_bytes);
    out->readback_bytes = bh_counter_read(&g_counters.readback_bytes);
    AcquireSRWLockShared(&g_percentiles.lock);
    out->gpu_ns_p50 = g_percentiles.p50_ns;
    out->gpu_ns_p99 = g_percentiles.p99_ns;
    ReleaseSRWLockShared(&g_percentiles.lock);
    return 1u;
}
