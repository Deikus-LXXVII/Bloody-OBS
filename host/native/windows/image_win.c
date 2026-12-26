#include <stdlib.h>
#include <string.h>
#include "win_internal.h"
#include <wincodec.h>

#define BH_IMAGE_PATH_CAP 1024
#define BH_ANIMATION_MAX_FRAMES 256u
#define BH_ANIMATION_MAX_BYTES (512ull * 1024u * 1024u)
#define BH_ANIMATION_DELAY_UNIT_NS 10000000ull
#define BH_ANIMATION_MIN_DELAY_NS 20000000ull
#define BH_ANIMATION_DEFAULT_DELAY_NS 100000000ull
#define BH_GIF_DISPOSE_BACKGROUND 2u
#define BH_GIF_DISPOSE_PREVIOUS 3u
#define BH_PNG_EDGE_LIMIT 16384u
#define BH_PNG_STRIP_ROWS 64u

typedef struct BhAnimationFrame {
    ID3D11Texture2D *texture;
    uint64_t delay_ns;
} BhAnimationFrame;

typedef struct BhAnimation {
    BhAnimationFrame *frames;
    uint32_t count;
    uint32_t width;
    uint32_t height;
    uint64_t cycle_ns;
} BhAnimation;

typedef struct BhGifPlacement {
    uint32_t left;
    uint32_t top;
    uint32_t disposal;
    uint64_t delay_ns;
} BhGifPlacement;

typedef struct BhGifCanvas {
    uint32_t width;
    uint32_t height;
    size_t bytes;
    uint8_t *pixels;
    uint8_t *before_frame;
} BhGifCanvas;

typedef struct BhImage {
    BhPublisher publisher;
    SRWLOCK playback;
    BhAnimation animation;
    uint32_t shown;
    uint64_t started_ns;
    uint64_t paused_at_ns;
} BhImage;

static void bh_animation_free(BhAnimation *animation) {
    for (uint32_t i = 0; i < animation->count; ++i) {
        BH_RELEASE(animation->frames[i].texture);
    }
    free(animation->frames);
    memset(animation, 0, sizeof(*animation));
}

static uint32_t bh_gif_number(IWICMetadataQueryReader *metadata, const wchar_t *name) {
    PROPVARIANT value;
    PropVariantInit(&value);
    uint32_t number = 0u;
    if (metadata != NULL && SUCCEEDED(IWICMetadataQueryReader_GetMetadataByName(metadata, name, &value))) {
        number = value.vt == VT_UI2 ? value.uiVal : value.vt == VT_UI1 ? value.bVal : 0u;
    }
    PropVariantClear(&value);
    return number;
}

static BhGifPlacement bh_gif_placement(IWICBitmapFrameDecode *frame) {
    IWICMetadataQueryReader *metadata = NULL;
    IWICBitmapFrameDecode_GetMetadataQueryReader(frame, &metadata);
    BhGifPlacement placement = {0};
    placement.left = bh_gif_number(metadata, L"/imgdesc/Left");
    placement.top = bh_gif_number(metadata, L"/imgdesc/Top");
    placement.disposal = bh_gif_number(metadata, L"/grctlext/Disposal");
    placement.delay_ns = bh_gif_number(metadata, L"/grctlext/Delay") * BH_ANIMATION_DELAY_UNIT_NS;
    if (placement.delay_ns < BH_ANIMATION_MIN_DELAY_NS) {
        placement.delay_ns = BH_ANIMATION_DEFAULT_DELAY_NS;
    }
    BH_RELEASE(metadata);
    return placement;
}

static HRESULT bh_image_pixels(IWICImagingFactory *factory, IWICBitmapFrameDecode *frame, uint64_t max_bytes, uint8_t **pixels_out,
                               uint32_t *width_out, uint32_t *height_out) {
    IWICFormatConverter *converter = NULL;
    UINT width = 0u;
    UINT height = 0u;
    HRESULT result = IWICImagingFactory_CreateFormatConverter(factory, &converter);
    if (SUCCEEDED(result)) {
        result = IWICFormatConverter_Initialize(converter, (IWICBitmapSource *)frame, &GUID_WICPixelFormat32bppPBGRA,
                                                WICBitmapDitherTypeNone, NULL, 0.0, WICBitmapPaletteTypeCustom);
    }
    if (SUCCEEDED(result)) {
        result = IWICFormatConverter_GetSize(converter, &width, &height);
    }
    if (SUCCEEDED(result) && (width == 0u || height == 0u || width > D3D11_REQ_TEXTURE2D_U_OR_V_DIMENSION ||
                              height > D3D11_REQ_TEXTURE2D_U_OR_V_DIMENSION)) {
        result = E_BOUNDS;
    }
    uint64_t bytes = (uint64_t)width * height * 4u;
    if (SUCCEEDED(result) && bytes > max_bytes) {
        result = E_OUTOFMEMORY;
    }
    uint8_t *pixels = NULL;
    if (SUCCEEDED(result)) {
        pixels = (uint8_t *)malloc((size_t)bytes);
        result = pixels != NULL
                     ? IWICFormatConverter_CopyPixels(converter, NULL, width * 4u, (UINT)bytes, pixels)
                     : E_OUTOFMEMORY;
    }
    if (SUCCEEDED(result)) {
        *pixels_out = pixels;
        *width_out = width;
        *height_out = height;
    } else {
        free(pixels);
    }
    BH_RELEASE(converter);
    return result;
}

static HRESULT bh_gif_canvas_open(IWICBitmapDecoder *decoder, BhGifCanvas *canvas) {
    IWICMetadataQueryReader *metadata = NULL;
    IWICBitmapDecoder_GetMetadataQueryReader(decoder, &metadata);
    canvas->width = bh_gif_number(metadata, L"/logscrdesc/Width");
    canvas->height = bh_gif_number(metadata, L"/logscrdesc/Height");
    BH_RELEASE(metadata);
    if (canvas->width == 0u || canvas->height == 0u || canvas->width > D3D11_REQ_TEXTURE2D_U_OR_V_DIMENSION ||
        canvas->height > D3D11_REQ_TEXTURE2D_U_OR_V_DIMENSION) {
        return E_BOUNDS;
    }
    uint64_t bytes = (uint64_t)canvas->width * canvas->height * 4u;
    if (bytes > BH_ANIMATION_MAX_BYTES) {
        return E_OUTOFMEMORY;
    }
    canvas->bytes = (size_t)bytes;
    canvas->pixels = (uint8_t *)calloc(1, canvas->bytes);
    return canvas->pixels != NULL ? S_OK : E_OUTOFMEMORY;
}

static void bh_gif_canvas_close(BhGifCanvas *canvas) {
    free(canvas->pixels);
    free(canvas->before_frame);
}

static bool bh_gif_affords(const BhGifCanvas *canvas, const BhGifPlacement *placement, uint32_t frames) {
    uint64_t overhead = 2u + (canvas->before_frame != NULL || placement->disposal == BH_GIF_DISPOSE_PREVIOUS ? 1u : 0u);
    return ((uint64_t)frames + overhead) * canvas->bytes <= BH_ANIMATION_MAX_BYTES;
}

static HRESULT bh_gif_remember(BhGifCanvas *canvas) {
    if (canvas->before_frame == NULL) {
        canvas->before_frame = (uint8_t *)malloc(canvas->bytes);
    }
    if (canvas->before_frame == NULL) {
        return E_OUTOFMEMORY;
    }
    memcpy(canvas->before_frame, canvas->pixels, canvas->bytes);
    return S_OK;
}

static uint32_t bh_gif_visible(uint32_t offset, uint32_t length, uint32_t limit) {
    return offset >= limit ? 0u : length < limit - offset ? length : limit - offset;
}

static void bh_gif_draw(BhGifCanvas *canvas, const BhGifPlacement *placement, const uint8_t *pixels, uint32_t width,
                        uint32_t height) {
    uint32_t columns = bh_gif_visible(placement->left, width, canvas->width);
    uint32_t rows = bh_gif_visible(placement->top, height, canvas->height);
    for (uint32_t row = 0; row < rows; ++row) {
        const uint32_t *source = (const uint32_t *)(const void *)(pixels + (size_t)row * width * 4u);
        uint32_t *destination = (uint32_t *)(void *)canvas->pixels + (size_t)(placement->top + row) * canvas->width + placement->left;
        for (uint32_t column = 0; column < columns; ++column) {
            if (source[column] >> 24 != 0u) {
                destination[column] = source[column];
            }
        }
    }
}

static void bh_gif_dispose(BhGifCanvas *canvas, const BhGifPlacement *placement, uint32_t width, uint32_t height) {
    if (placement->disposal == BH_GIF_DISPOSE_PREVIOUS) {
        memcpy(canvas->pixels, canvas->before_frame, canvas->bytes);
    } else if (placement->disposal == BH_GIF_DISPOSE_BACKGROUND) {
        uint32_t columns = bh_gif_visible(placement->left, width, canvas->width);
        uint32_t rows = bh_gif_visible(placement->top, height, canvas->height);
        for (uint32_t row = 0; row < rows; ++row) {
            memset(canvas->pixels + ((size_t)(placement->top + row) * canvas->width + placement->left) * 4u, 0, (size_t)columns * 4u);
        }
    }
}

static HRESULT bh_gif_upload(ID3D11Device *device, const BhGifCanvas *canvas, ID3D11Texture2D **texture_out) {
    D3D11_TEXTURE2D_DESC desc = {0};
    desc.Width = canvas->width;
    desc.Height = canvas->height;
    desc.MipLevels = 1;
    desc.ArraySize = 1;
    desc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    desc.SampleDesc.Count = 1;
    desc.Usage = D3D11_USAGE_IMMUTABLE;
    desc.BindFlags = D3D11_BIND_SHADER_RESOURCE;
    D3D11_SUBRESOURCE_DATA contents = {canvas->pixels, canvas->width * 4u, 0u};
    return ID3D11Device_CreateTexture2D(device, &desc, &contents, texture_out);
}

static HRESULT bh_gif_add_frame(IWICImagingFactory *factory, IWICBitmapDecoder *decoder, ID3D11Device *device, uint32_t index,
                                BhGifCanvas *canvas, BhAnimationFrame *out) {
    IWICBitmapFrameDecode *frame = NULL;
    uint8_t *pixels = NULL;
    uint32_t width = 0u;
    uint32_t height = 0u;
    BhGifPlacement placement = {0};
    HRESULT result = IWICBitmapDecoder_GetFrame(decoder, index, &frame);
    if (SUCCEEDED(result)) {
        placement = bh_gif_placement(frame);
        result = bh_gif_affords(canvas, &placement, index + 1u)
                     ? bh_image_pixels(factory, frame, BH_ANIMATION_MAX_BYTES, &pixels, &width, &height)
                     : E_OUTOFMEMORY;
    }
    if (SUCCEEDED(result) && placement.disposal == BH_GIF_DISPOSE_PREVIOUS) {
        result = bh_gif_remember(canvas);
    }
    if (SUCCEEDED(result)) {
        bh_gif_draw(canvas, &placement, pixels, width, height);
        result = bh_gif_upload(device, canvas, &out->texture);
    }
    if (SUCCEEDED(result)) {
        out->delay_ns = placement.delay_ns;
        bh_gif_dispose(canvas, &placement, width, height);
    }
    free(pixels);
    BH_RELEASE(frame);
    return result;
}

static HRESULT bh_gif_decode(IWICImagingFactory *factory, IWICBitmapDecoder *decoder, BhAnimation *animation) {
    BhGifCanvas canvas = {0};
    UINT available = 0u;
    ID3D11Device *device = bh_gfx_retain_device();
    HRESULT result = device != NULL ? IWICBitmapDecoder_GetFrameCount(decoder, &available) : E_NOINTERFACE;
    if (SUCCEEDED(result)) {
        result = bh_gif_canvas_open(decoder, &canvas);
    }
    if (SUCCEEDED(result)) {
        uint32_t wanted = available < BH_ANIMATION_MAX_FRAMES ? available : BH_ANIMATION_MAX_FRAMES;
        animation->width = canvas.width;
        animation->height = canvas.height;
        animation->frames = (BhAnimationFrame *)calloc(wanted > 0u ? wanted : 1u, sizeof(BhAnimationFrame));
        result = animation->frames != NULL ? S_OK : E_OUTOFMEMORY;
        while (SUCCEEDED(result) && animation->count < wanted) {
            BhAnimationFrame *next = &animation->frames[animation->count];
            result = bh_gif_add_frame(factory, decoder, device, animation->count, &canvas, next);
            if (SUCCEEDED(result)) {
                animation->cycle_ns += next->delay_ns;
                animation->count += 1u;
            }
        }
    }
    bh_gif_canvas_close(&canvas);
    BH_RELEASE(device);
    if (animation->count > 0u) {
        return S_OK;
    }
    bh_animation_free(animation);
    return FAILED(result) ? result : WINCODEC_ERR_FRAMEMISSING;
}

static bool bh_image_fit_publisher(BhPublisher *publisher, uint32_t width, uint32_t height) {
    AcquireSRWLockExclusive(&publisher->lock);
    bool fits = publisher->texture != 0u && publisher->width == width && publisher->height == height;
    if (!fits && !publisher->retired) {
        uint64_t texture = bh_gfx_add_texture(BH_GFX_TEXTURE, width, height, DXGI_FORMAT_B8G8R8A8_UNORM, NULL, publisher->flags);
        if (texture != 0u) {
            bh_common_mailbox_clear(publisher->slot);
            bh_gfx_release(publisher->texture);
            publisher->texture = texture;
            publisher->width = width;
            publisher->height = height;
            fits = true;
        }
    }
    ReleaseSRWLockExclusive(&publisher->lock);
    return fits;
}

static bool bh_image_show_locked(BhImage *image, const BhAnimation *animation, uint32_t index, uint64_t now) {
    if (!bh_image_fit_publisher(&image->publisher, animation->width, animation->height)) {
        return false;
    }
    ID3D11Texture2D *target = bh_publisher_begin(&image->publisher, animation->width, animation->height);
    if (target == NULL) {
        return false;
    }
    ID3D11DeviceContext_CopyResource(bh_gfx_context(), (ID3D11Resource *)target, (ID3D11Resource *)animation->frames[index].texture);
    bh_publisher_end(&image->publisher, true, now, 0u);
    image->shown = index;
    return true;
}

static bool bh_image_play(BhImage *image, BhAnimation *animation) {
    uint64_t now = bh_now_ns();
    AcquireSRWLockExclusive(&image->playback);
    bool shown = bh_image_show_locked(image, animation, 0u, now);
    if (shown) {
        BhAnimation replaced = image->animation;
        image->animation = *animation;
        *animation = replaced;
        image->started_ns = now;
        image->paused_at_ns = image->paused_at_ns != 0u ? now : 0u;
        if (image->animation.count == 1u) {
            bh_animation_free(&image->animation);
        }
    }
    ReleaseSRWLockExclusive(&image->playback);
    bh_animation_free(animation);
    return shown;
}

static HRESULT bh_image_load_still(BhImage *image, IWICImagingFactory *factory, IWICBitmapDecoder *decoder) {
    IWICBitmapFrameDecode *frame = NULL;
    uint8_t *pixels = NULL;
    uint32_t width = 0u;
    uint32_t height = 0u;
    HRESULT result = IWICBitmapDecoder_GetFrame(decoder, 0, &frame);
    if (SUCCEEDED(result)) {
        result = bh_image_pixels(factory, frame, UINT_MAX, &pixels, &width, &height);
    }
    if (SUCCEEDED(result)) {
        AcquireSRWLockExclusive(&image->playback);
        bool shown = bh_image_fit_publisher(&image->publisher, width, height) &&
                     bh_publisher_pixels(&image->publisher, pixels, width * 4u, width, height);
        if (shown) {
            bh_animation_free(&image->animation);
        }
        result = shown ? S_OK : E_FAIL;
        ReleaseSRWLockExclusive(&image->playback);
    }
    free(pixels);
    BH_RELEASE(frame);
    return result;
}

static HRESULT bh_image_load(BhImage *image, const wchar_t *path) {
    IWICImagingFactory *factory = NULL;
    IWICBitmapDecoder *decoder = NULL;
    GUID container = {0};
    HRESULT result = CoCreateInstance(&CLSID_WICImagingFactory, NULL, CLSCTX_INPROC_SERVER, &IID_IWICImagingFactory,
                                      (void **)&factory);
    if (SUCCEEDED(result)) {
        result = IWICImagingFactory_CreateDecoderFromFilename(factory, path, NULL, GENERIC_READ, WICDecodeMetadataCacheOnDemand,
                                                              &decoder);
    }
    if (SUCCEEDED(result)) {
        result = IWICBitmapDecoder_GetContainerFormat(decoder, &container);
    }
    if (SUCCEEDED(result) && IsEqualGUID(&container, &GUID_ContainerFormatGif)) {
        BhAnimation animation = {0};
        result = bh_gif_decode(factory, decoder, &animation);
        if (SUCCEEDED(result) && !bh_image_play(image, &animation)) {
            result = E_FAIL;
        }
    } else if (SUCCEEDED(result)) {
        result = bh_image_load_still(image, factory, decoder);
    }
    BH_RELEASE(decoder);
    BH_RELEASE(factory);
    return result;
}

static uint32_t bh_image_update(void *impl, const uint8_t *bytes, size_t len) {
    BhImage *image = (BhImage *)impl;
    BhConfig config;
    wchar_t path[BH_IMAGE_PATH_CAP];
    if (!bh_config_parse(bytes, len, &config)) {
        return 0u;
    }
    bool named = bh_config_path(&config, "path", path, BH_IMAGE_PATH_CAP) && path[0] != L'\0';
    bh_config_free(&config);
    if (!named) {
        bh_common_set_error("image source needs a config with a path");
        return 0u;
    }
    HRESULT result = bh_image_load(image, path);
    return SUCCEEDED(result) ? 1u : bh_win_fail("image decode", result);
}

static uint32_t bh_image_frame_due(const BhImage *image, uint64_t now) {
    const BhAnimation *animation = &image->animation;
    uint64_t position = (now - image->started_ns) % animation->cycle_ns;
    uint32_t due = 0u;
    while (due + 1u < animation->count && position >= animation->frames[due].delay_ns) {
        position -= animation->frames[due].delay_ns;
        ++due;
    }
    return due;
}

static void bh_image_poll(void *impl) {
    BhImage *image = (BhImage *)impl;
    AcquireSRWLockExclusive(&image->playback);
    uint64_t now = bh_now_ns();
    if (image->animation.count > 1u && image->paused_at_ns == 0u && now > image->started_ns) {
        uint32_t due = bh_image_frame_due(image, now);
        if (due != image->shown) {
            bh_image_show_locked(image, &image->animation, due, now);
        }
    }
    ReleaseSRWLockExclusive(&image->playback);
}

static void bh_image_set_active(void *impl, bool active) {
    BhImage *image = (BhImage *)impl;
    AcquireSRWLockExclusive(&image->playback);
    uint64_t now = bh_now_ns();
    if (!active && image->paused_at_ns == 0u) {
        image->paused_at_ns = now;
    } else if (active && image->paused_at_ns != 0u) {
        image->started_ns += now - image->paused_at_ns;
        image->paused_at_ns = 0u;
    }
    ReleaseSRWLockExclusive(&image->playback);
}

static void bh_image_destroy(void *impl) {
    BhImage *image = (BhImage *)impl;
    bh_publisher_retire(&image->publisher);
    bh_animation_free(&image->animation);
    free(image);
}

static void *bh_image_open(const BhSourceDesc *desc, const uint8_t *bytes, size_t len, uint32_t slot, uint64_t handle) {
    (void)desc;
    BhImage *image = (BhImage *)calloc(1, sizeof(BhImage));
    if (image == NULL) {
        return NULL;
    }
    InitializeSRWLock(&image->playback);
    bh_publisher_init(&image->publisher, slot, handle, BH_TEXTURE_PREMULTIPLIED);
    if (!bh_image_update(image, bytes, len)) {
        bh_image_destroy(image);
        return NULL;
    }
    return image;
}

const BhSourceProvider bh_image_provider = {bh_image_open, bh_image_destroy, bh_image_update, bh_image_set_active,
                                            bh_image_poll, NULL};

static HRESULT bh_png_write_rows(IWICBitmapFrameEncode *frame, const uint8_t *rgba, uint32_t width, uint32_t height) {
    size_t row_bytes = (size_t)width * 4u;
    uint8_t *bgra = (uint8_t *)malloc(row_bytes * BH_PNG_STRIP_ROWS);
    if (bgra == NULL) {
        return E_OUTOFMEMORY;
    }
    HRESULT result = S_OK;
    for (uint32_t row = 0u; row < height && SUCCEEDED(result); row += BH_PNG_STRIP_ROWS) {
        uint32_t rows = height - row < BH_PNG_STRIP_ROWS ? height - row : BH_PNG_STRIP_ROWS;
        size_t strip_bytes = row_bytes * rows;
        const uint8_t *source = rgba + (size_t)row * row_bytes;
        for (size_t offset = 0u; offset < strip_bytes; offset += 4u) {
            bgra[offset] = source[offset + 2u];
            bgra[offset + 1u] = source[offset + 1u];
            bgra[offset + 2u] = source[offset];
            bgra[offset + 3u] = source[offset + 3u];
        }
        result = IWICBitmapFrameEncode_WritePixels(frame, rows, (UINT)row_bytes, (UINT)strip_bytes, bgra);
    }
    free(bgra);
    return result;
}

static HRESULT bh_png_encode(IStream *stream, const uint8_t *rgba, uint32_t width, uint32_t height) {
    IWICImagingFactory *factory = NULL;
    IWICBitmapEncoder *encoder = NULL;
    IWICBitmapFrameEncode *frame = NULL;
    HRESULT result = CoCreateInstance(&CLSID_WICImagingFactory, NULL, CLSCTX_INPROC_SERVER, &IID_IWICImagingFactory,
                                      (void **)&factory);
    if (SUCCEEDED(result)) {
        result = IWICImagingFactory_CreateEncoder(factory, &GUID_ContainerFormatPng, NULL, &encoder);
    }
    if (SUCCEEDED(result)) {
        result = IWICBitmapEncoder_Initialize(encoder, stream, WICBitmapEncoderNoCache);
    }
    if (SUCCEEDED(result)) {
        result = IWICBitmapEncoder_CreateNewFrame(encoder, &frame, NULL);
    }
    if (SUCCEEDED(result)) {
        result = IWICBitmapFrameEncode_Initialize(frame, NULL);
    }
    if (SUCCEEDED(result)) {
        result = IWICBitmapFrameEncode_SetSize(frame, width, height);
    }
    if (SUCCEEDED(result)) {
        WICPixelFormatGUID format = GUID_WICPixelFormat32bppBGRA;
        result = IWICBitmapFrameEncode_SetPixelFormat(frame, &format);
        if (SUCCEEDED(result) && !IsEqualGUID(&format, &GUID_WICPixelFormat32bppBGRA)) {
            result = WINCODEC_ERR_UNSUPPORTEDPIXELFORMAT;
        }
    }
    if (SUCCEEDED(result)) {
        result = bh_png_write_rows(frame, rgba, width, height);
    }
    if (SUCCEEDED(result)) {
        result = IWICBitmapFrameEncode_Commit(frame);
    }
    if (SUCCEEDED(result)) {
        result = IWICBitmapEncoder_Commit(encoder);
    }
    BH_RELEASE(frame);
    BH_RELEASE(encoder);
    BH_RELEASE(factory);
    return result;
}

static HRESULT bh_png_copy_out(IStream *stream, uint8_t *out, size_t cap, uint64_t *written_out, bool *copied_out) {
    STATSTG stat = {0};
    HGLOBAL memory = NULL;
    HRESULT result = IStream_Stat(stream, &stat, STATFLAG_NONAME);
    if (SUCCEEDED(result)) {
        result = GetHGlobalFromStream(stream, &memory);
    }
    if (FAILED(result)) {
        return result;
    }
    uint64_t size = stat.cbSize.QuadPart;
    if (size == 0u) {
        return E_UNEXPECTED;
    }
    if (out != NULL && size <= cap) {
        const void *bytes = GlobalLock(memory);
        if (bytes == NULL) {
            return HRESULT_FROM_WIN32(GetLastError());
        }
        memcpy(out, bytes, (size_t)size);
        GlobalUnlock(memory);
        *copied_out = true;
    }
    *written_out = size;
    return S_OK;
}

uint32_t bh_img_encode_png(const uint8_t *rgba, size_t rgba_len, uint32_t width, uint32_t height, uint8_t *out, size_t cap,
                           uint64_t *written_out) {
    if (written_out == NULL) {
        return bh_win_refuse("PNG encoding needs a size output");
    }
    *written_out = 0u;
    if (rgba == NULL || width == 0u || height == 0u || width > BH_PNG_EDGE_LIMIT || height > BH_PNG_EDGE_LIMIT ||
        rgba_len != (size_t)width * height * 4u) {
        return bh_win_refuse("PNG encoding needs an RGBA buffer that matches its size");
    }
    HRESULT apartment = CoInitializeEx(NULL, COINIT_MULTITHREADED);
    if (FAILED(apartment) && apartment != RPC_E_CHANGED_MODE) {
        return bh_win_fail("PNG encoder apartment", apartment);
    }
    bool copied = false;
    IStream *stream = NULL;
    HRESULT result = CreateStreamOnHGlobal(NULL, TRUE, &stream);
    if (SUCCEEDED(result)) {
        result = bh_png_encode(stream, rgba, width, height);
    }
    if (SUCCEEDED(result)) {
        result = bh_png_copy_out(stream, out, cap, written_out, &copied);
    }
    BH_RELEASE(stream);
    if (SUCCEEDED(apartment)) {
        CoUninitialize();
    }
    if (FAILED(result)) {
        return bh_win_fail("PNG encoder", result);
    }
    return copied ? 1u : 0u;
}
