#include <stdlib.h>
#include "win_internal.h"
#include <wincodec.h>

#define BH_IMAGE_PATH_CAP 1024

typedef struct BhImage {
    BhPublisher publisher;
} BhImage;

static HRESULT bh_image_decode(const wchar_t *path, uint8_t **pixels_out, uint32_t *width_out, uint32_t *height_out) {
    IWICImagingFactory *factory = NULL;
    IWICBitmapDecoder *decoder = NULL;
    IWICBitmapFrameDecode *frame = NULL;
    IWICFormatConverter *converter = NULL;
    UINT width = 0u;
    UINT height = 0u;
    HRESULT result = CoCreateInstance(&CLSID_WICImagingFactory, NULL, CLSCTX_INPROC_SERVER, &IID_IWICImagingFactory,
                                      (void **)&factory);
    if (SUCCEEDED(result)) {
        result = IWICImagingFactory_CreateDecoderFromFilename(factory, path, NULL, GENERIC_READ, WICDecodeMetadataCacheOnDemand,
                                                              &decoder);
    }
    if (SUCCEEDED(result)) {
        result = IWICBitmapDecoder_GetFrame(decoder, 0, &frame);
    }
    if (SUCCEEDED(result)) {
        result = IWICImagingFactory_CreateFormatConverter(factory, &converter);
    }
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
    uint8_t *pixels = NULL;
    if (SUCCEEDED(result)) {
        size_t bytes = (size_t)width * height * 4u;
        pixels = (uint8_t *)malloc(bytes);
        result = pixels != NULL && bytes <= UINT_MAX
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
    BH_RELEASE(frame);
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
    uint8_t *pixels = NULL;
    uint32_t width = 0u;
    uint32_t height = 0u;
    HRESULT result = bh_image_decode(path, &pixels, &width, &height);
    if (FAILED(result)) {
        return bh_win_fail("image decode", result);
    }
    bool published = bh_publisher_pixels(&image->publisher, pixels, width * 4u, width, height);
    free(pixels);
    return published ? 1u : 0u;
}

static void bh_image_destroy(void *impl) {
    BhImage *image = (BhImage *)impl;
    bh_publisher_retire(&image->publisher);
    free(image);
}

static void *bh_image_open(const BhSourceDesc *desc, const uint8_t *bytes, size_t len, uint32_t slot, uint64_t handle) {
    (void)desc;
    BhImage *image = (BhImage *)calloc(1, sizeof(BhImage));
    if (image == NULL) {
        return NULL;
    }
    bh_publisher_init(&image->publisher, slot, handle, BH_TEXTURE_PREMULTIPLIED);
    if (!bh_image_update(image, bytes, len)) {
        bh_image_destroy(image);
        return NULL;
    }
    return image;
}

const BhSourceProvider bh_image_provider = {bh_image_open, bh_image_destroy, bh_image_update, NULL, NULL};
