#include <stdlib.h>
#include <string.h>
#include <wchar.h>
#include "win_internal.h"
#include <mferror.h>
#include <mfobjects.h>
#include <mfreadwrite.h>

#pragma comment(lib, "mfreadwrite.lib")

#define BH_MEDIA_PATH_CAP 1024
#define BH_MEDIA_AUDIO_RATE 48000u
#define BH_MEDIA_AUDIO_CHANNELS 2u
#define BH_MEDIA_AUDIO_LEAD_NS 40000000ull
#define BH_MEDIA_STALL_NS 500000000ull
#define BH_MEDIA_EARLY_NS 500000ull
#define BH_MEDIA_MIN_SPEED 0.1
#define BH_MEDIA_MAX_SPEED 8.0
#define BH_MEDIA_HNS_PER_MS 10000.0
#define BH_MEDIA_MAX_SEEK_MS 9.0e14
#define BH_MEDIA_NO_SKIP (-1)

typedef struct BhMediaSettings {
    bool loop;
    bool paused;
    bool hardware;
    double speed;
    wchar_t path[BH_MEDIA_PATH_CAP];
} BhMediaSettings;

typedef struct BhMediaRequest {
    bool reopen;
    bool play;
    bool seek;
    int64_t seek_hns;
} BhMediaRequest;

typedef struct BhMediaStream {
    bool present;
    bool ended;
    IMFSample *sample;
    int64_t time_hns;
    int64_t end_hns;
} BhMediaStream;

typedef struct BhMediaFormat {
    uint32_t coded_width;
    uint32_t coded_height;
    uint32_t width;
    uint32_t height;
    uint32_t rotation;
    uint32_t stride;
    DXGI_FORMAT pixels;
    RECT aperture;
    D3D11_VIDEO_PROCESSOR_COLOR_SPACE color;
} BhMediaFormat;

typedef struct BhMediaSession {
    IMFSourceReader *reader;
    IMFDXGIDeviceManager *manager;
    ID3D11VideoProcessorEnumerator *enumerator;
    ID3D11VideoProcessor *processor;
    ID3D11Texture2D *upload;
    BhMediaFormat format;
    BhMediaStream video;
    BhMediaStream audio;
    uint64_t audio_port;
} BhMediaSession;

typedef struct BhMediaTimeline {
    bool anchored;
    int64_t anchor_hns;
    uint64_t anchor_ns;
    double speed;
} BhMediaTimeline;

typedef struct BhMedia {
    BhPublisher publisher;
    BhWorker worker;
    SRWLOCK lock;
    BhMediaSettings settings;
    BhMediaRequest request;
    _Atomic uint32_t active;
    BhMediaSession session;
} BhMedia;

static void bh_media_drop_processor(BhMediaSession *session) {
    BH_RELEASE(session->processor);
    BH_RELEASE(session->enumerator);
    BH_RELEASE(session->upload);
}

static void bh_media_session_close(BhMediaSession *session) {
    BH_RELEASE(session->video.sample);
    BH_RELEASE(session->audio.sample);
    BH_RELEASE(session->reader);
    BH_RELEASE(session->manager);
    bh_media_drop_processor(session);
    if (session->audio_port != 0u) {
        bh_audio_close(session->audio_port);
    }
    memset(session, 0, sizeof(*session));
}

static UINT32 bh_media_color_attribute(IMFMediaType *decoded, IMFMediaType *native, const GUID *key, UINT32 fallback) {
    UINT32 value = 0u;
    if (SUCCEEDED(IMFMediaType_GetUINT32(decoded, key, &value)) ||
        (native != NULL && SUCCEEDED(IMFMediaType_GetUINT32(native, key, &value)))) {
        return value;
    }
    return fallback;
}

static HRESULT bh_media_refresh_format(BhMediaSession *session) {
    IMFMediaType *type = NULL;
    HRESULT result = IMFSourceReader_GetCurrentMediaType(session->reader, (DWORD)MF_SOURCE_READER_FIRST_VIDEO_STREAM, &type);
    if (FAILED(result)) {
        return result;
    }
    BhMediaFormat format = {0};
    UINT64 size = 0u;
    GUID subtype = {0};
    result = IMFMediaType_GetUINT64(type, &MF_MT_FRAME_SIZE, &size);
    if (SUCCEEDED(result)) {
        result = IMFMediaType_GetGUID(type, &MF_MT_SUBTYPE, &subtype);
    }
    format.coded_width = (uint32_t)(size >> 32);
    format.coded_height = (uint32_t)size;
    format.pixels = IsEqualGUID(&subtype, &MFVideoFormat_P010)   ? DXGI_FORMAT_P010
                    : IsEqualGUID(&subtype, &MFVideoFormat_NV12) ? DXGI_FORMAT_NV12
                                                                 : DXGI_FORMAT_UNKNOWN;
    UINT32 stride = 0u;
    if (SUCCEEDED(IMFMediaType_GetUINT32(type, &MF_MT_DEFAULT_STRIDE, &stride)) && (INT32)stride > 0) {
        format.stride = stride;
    }
    format.aperture = (RECT){0, 0, (LONG)format.coded_width, (LONG)format.coded_height};
    MFVideoArea area = {0};
    if (SUCCEEDED(IMFMediaType_GetBlob(type, &MF_MT_MINIMUM_DISPLAY_APERTURE, (UINT8 *)&area, sizeof(area), NULL)) &&
        area.Area.cx > 0 && area.Area.cy > 0 && area.OffsetX.value >= 0 && area.OffsetY.value >= 0 &&
        (uint64_t)area.OffsetX.value + (uint64_t)area.Area.cx <= format.coded_width &&
        (uint64_t)area.OffsetY.value + (uint64_t)area.Area.cy <= format.coded_height) {
        format.aperture = (RECT){area.OffsetX.value, area.OffsetY.value, area.OffsetX.value + area.Area.cx,
                                 area.OffsetY.value + area.Area.cy};
    }
    format.width = (uint32_t)(format.aperture.right - format.aperture.left);
    format.height = (uint32_t)(format.aperture.bottom - format.aperture.top);
    IMFMediaType *native = NULL;
    if (FAILED(IMFSourceReader_GetNativeMediaType(session->reader, (DWORD)MF_SOURCE_READER_FIRST_VIDEO_STREAM, 0, &native))) {
        native = NULL;
    }
    UINT32 matrix = bh_media_color_attribute(type, native, &MF_MT_YUV_MATRIX,
                                             format.height >= 720u ? (UINT32)MFVideoTransferMatrix_BT709
                                                                   : (UINT32)MFVideoTransferMatrix_BT601);
    UINT32 range = bh_media_color_attribute(type, native, &MF_MT_VIDEO_NOMINAL_RANGE, (UINT32)MFNominalRange_16_235);
    BH_RELEASE(native);
    format.color.YCbCr_Matrix = matrix == (UINT32)MFVideoTransferMatrix_BT601 ? 0u : 1u;
    format.color.Nominal_Range = range == (UINT32)MFNominalRange_0_255 ? D3D11_VIDEO_PROCESSOR_NOMINAL_RANGE_0_255
                                                                       : D3D11_VIDEO_PROCESSOR_NOMINAL_RANGE_16_235;
    UINT32 rotation = 0u;
    format.rotation = SUCCEEDED(IMFMediaType_GetUINT32(type, &MF_MT_VIDEO_ROTATION, &rotation)) ? rotation : 0u;
    IMFMediaType_Release(type);
    if (FAILED(result) || format.pixels == DXGI_FORMAT_UNKNOWN || format.width == 0u || format.height == 0u ||
        format.coded_width > D3D11_REQ_TEXTURE2D_U_OR_V_DIMENSION ||
        format.coded_height > D3D11_REQ_TEXTURE2D_U_OR_V_DIMENSION) {
        return MF_E_INVALIDMEDIATYPE;
    }
    if (memcmp(&format, &session->format, sizeof(format)) != 0) {
        bh_media_drop_processor(session);
        session->format = format;
    }
    return S_OK;
}

static HRESULT bh_media_request_type(IMFSourceReader *reader, DWORD stream, const GUID *major, const GUID *subtype) {
    IMFMediaType *type = NULL;
    HRESULT result = MFCreateMediaType(&type);
    if (FAILED(result)) {
        return result;
    }
    IMFMediaType_SetGUID(type, &MF_MT_MAJOR_TYPE, major);
    IMFMediaType_SetGUID(type, &MF_MT_SUBTYPE, subtype);
    if (IsEqualGUID(major, &MFMediaType_Audio)) {
        IMFMediaType_SetUINT32(type, &MF_MT_AUDIO_NUM_CHANNELS, BH_MEDIA_AUDIO_CHANNELS);
        IMFMediaType_SetUINT32(type, &MF_MT_AUDIO_SAMPLES_PER_SECOND, BH_MEDIA_AUDIO_RATE);
        IMFMediaType_SetUINT32(type, &MF_MT_AUDIO_BITS_PER_SAMPLE, 32u);
        IMFMediaType_SetUINT32(type, &MF_MT_AUDIO_BLOCK_ALIGNMENT, BH_MEDIA_AUDIO_CHANNELS * (UINT32)sizeof(float));
        IMFMediaType_SetUINT32(type, &MF_MT_AUDIO_AVG_BYTES_PER_SECOND,
                               BH_MEDIA_AUDIO_RATE * BH_MEDIA_AUDIO_CHANNELS * (UINT32)sizeof(float));
    }
    result = IMFSourceReader_SetCurrentMediaType(reader, stream, NULL, type);
    IMFMediaType_Release(type);
    return result;
}

static bool bh_media_has_stream(IMFSourceReader *reader, DWORD stream) {
    IMFMediaType *native = NULL;
    if (FAILED(IMFSourceReader_GetNativeMediaType(reader, stream, 0, &native))) {
        return false;
    }
    IMFMediaType_Release(native);
    return SUCCEEDED(IMFSourceReader_SetStreamSelection(reader, stream, TRUE));
}

static HRESULT bh_media_create_reader(BhMediaSession *session, const BhMediaSettings *settings) {
    IMFAttributes *attributes = NULL;
    HRESULT result = MFCreateAttributes(&attributes, 2);
    if (SUCCEEDED(result) && settings->hardware) {
        UINT token = 0u;
        result = MFCreateDXGIDeviceManager(&token, &session->manager);
        if (SUCCEEDED(result)) {
            bh_gfx_lock();
            ID3D11Device *device = bh_gfx_device();
            result = device != NULL && bh_gfx_multithread_protected()
                         ? IMFDXGIDeviceManager_ResetDevice(session->manager, (IUnknown *)device, token)
                         : E_NOINTERFACE;
            bh_gfx_unlock();
        }
        if (SUCCEEDED(result)) {
            IMFAttributes_SetUnknown(attributes, &MF_SOURCE_READER_D3D_MANAGER, (IUnknown *)session->manager);
            IMFAttributes_SetUINT32(attributes, &MF_READWRITE_ENABLE_HARDWARE_TRANSFORMS, TRUE);
        }
    } else if (SUCCEEDED(result)) {
        IMFAttributes_SetUINT32(attributes, &MF_SOURCE_READER_DISABLE_DXVA, TRUE);
    }
    if (SUCCEEDED(result)) {
        result = MFCreateSourceReaderFromURL(settings->path, attributes, &session->reader);
    }
    BH_RELEASE(attributes);
    return result;
}

static HRESULT bh_media_session_open(BhMediaSession *session, const BhMediaSettings *settings, BhPublisher *publisher,
                                     const BhWorker *worker) {
    if (!bh_media_foundation_start()) {
        return E_FAIL;
    }
    if (bh_worker_stopping(worker)) {
        return E_ABORT;
    }
    HRESULT result = bh_media_create_reader(session, settings);
    if (FAILED(result)) {
        return result;
    }
    if (bh_worker_stopping(worker)) {
        return E_ABORT;
    }
    IMFSourceReader_SetStreamSelection(session->reader, (DWORD)MF_SOURCE_READER_ALL_STREAMS, FALSE);
    DWORD video = (DWORD)MF_SOURCE_READER_FIRST_VIDEO_STREAM;
    DWORD audio = (DWORD)MF_SOURCE_READER_FIRST_AUDIO_STREAM;
    session->video.present = bh_media_has_stream(session->reader, video);
    if (session->video.present) {
        result = bh_media_request_type(session->reader, video, &MFMediaType_Video, &MFVideoFormat_NV12);
        if (FAILED(result)) {
            result = bh_media_request_type(session->reader, video, &MFMediaType_Video, &MFVideoFormat_P010);
        }
        if (SUCCEEDED(result)) {
            result = bh_media_refresh_format(session);
        }
        if (FAILED(result)) {
            return result;
        }
    }
    session->audio.present = bh_media_has_stream(session->reader, audio) &&
                             SUCCEEDED(bh_media_request_type(session->reader, audio, &MFMediaType_Audio, &MFAudioFormat_Float));
    if (!session->audio.present) {
        IMFSourceReader_SetStreamSelection(session->reader, audio, FALSE);
    }
    if (!session->video.present && !session->audio.present) {
        return MF_E_INVALIDSTREAMNUMBER;
    }
    if (session->audio.present) {
        if (bh_worker_stopping(worker)) {
            return E_ABORT;
        }
        uint64_t port = bh_audio_open_passive(BH_MEDIA_AUDIO_RATE, BH_MEDIA_AUDIO_CHANNELS);
        if (port != 0u) {
            bool keep = false;
            AcquireSRWLockExclusive(&publisher->lock);
            if (!publisher->retired && !bh_worker_stopping(worker)) {
                bh_win_event(BH_EV_WEB_AUDIO_PORT, 0u, publisher->handle, port);
                keep = true;
            }
            ReleaseSRWLockExclusive(&publisher->lock);
            if (!keep) {
                bh_audio_close(port);
                return E_ABORT;
            }
            session->audio_port = port;
        }
    }
    return S_OK;
}

static HRESULT bh_media_fill(BhMediaSession *session, BhMediaStream *stream, DWORD index, int64_t skip_hns) {
    while (stream->present && !stream->ended && stream->sample == NULL) {
        DWORD flags = 0u;
        LONGLONG time = 0;
        IMFSample *sample = NULL;
        HRESULT result = IMFSourceReader_ReadSample(session->reader, index, 0, NULL, &flags, &time, &sample);
        if (SUCCEEDED(result) && (flags & MF_SOURCE_READERF_ERROR) != 0u) {
            result = MF_E_INVALID_STREAM_DATA;
        }
        if (SUCCEEDED(result) && stream == &session->video && (flags & MF_SOURCE_READERF_CURRENTMEDIATYPECHANGED) != 0u) {
            result = bh_media_refresh_format(session);
        }
        if (FAILED(result)) {
            BH_RELEASE(sample);
            return result;
        }
        stream->ended = (flags & MF_SOURCE_READERF_ENDOFSTREAM) != 0u;
        if (sample == NULL) {
            continue;
        }
        LONGLONG duration = 0;
        if (FAILED(IMFSample_GetSampleDuration(sample, &duration))) {
            duration = 0;
        }
        if (skip_hns != BH_MEDIA_NO_SKIP && (duration > 0 ? time + duration <= skip_hns : time < skip_hns)) {
            IMFSample_Release(sample);
            continue;
        }
        stream->sample = sample;
        stream->time_hns = time;
        stream->end_hns = time + duration;
    }
    return S_OK;
}

static void bh_media_rewind(BhMediaSession *session, int64_t target_hns) {
    BH_RELEASE(session->video.sample);
    BH_RELEASE(session->audio.sample);
    PROPVARIANT position;
    PropVariantInit(&position);
    position.vt = VT_I8;
    position.hVal.QuadPart = target_hns;
    HRESULT result = IMFSourceReader_SetCurrentPosition(session->reader, &GUID_NULL, &position);
    session->video.ended = FAILED(result);
    session->audio.ended = FAILED(result);
    session->video.end_hns = 0;
    session->audio.end_hns = 0;
}

static bool bh_media_processor_locked(BhMediaSession *session) {
    ID3D11VideoDevice *device = bh_gfx_video_device();
    ID3D11VideoContext *context = bh_gfx_video_context();
    if (device == NULL || context == NULL) {
        return false;
    }
    D3D11_VIDEO_PROCESSOR_CONTENT_DESC content = {0};
    content.InputFrameFormat = D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE;
    content.InputWidth = session->format.coded_width;
    content.InputHeight = session->format.coded_height;
    content.OutputWidth = session->format.width;
    content.OutputHeight = session->format.height;
    content.Usage = D3D11_VIDEO_USAGE_OPTIMAL_SPEED;
    HRESULT result = ID3D11VideoDevice_CreateVideoProcessorEnumerator(device, &content, &session->enumerator);
    if (SUCCEEDED(result)) {
        result = ID3D11VideoDevice_CreateVideoProcessor(device, session->enumerator, 0, &session->processor);
    }
    if (FAILED(result)) {
        bh_media_drop_processor(session);
        bh_win_fail("media video processor", result);
        return false;
    }
    D3D11_VIDEO_PROCESSOR_COLOR_SPACE rgb = {0};
    rgb.Nominal_Range = D3D11_VIDEO_PROCESSOR_NOMINAL_RANGE_0_255;
    ID3D11VideoContext_VideoProcessorSetStreamColorSpace(context, session->processor, 0, &session->format.color);
    ID3D11VideoContext_VideoProcessorSetOutputColorSpace(context, session->processor, &rgb);
    ID3D11VideoContext_VideoProcessorSetStreamFrameFormat(context, session->processor, 0, D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE);
    ID3D11VideoContext_VideoProcessorSetStreamAutoProcessingMode(context, session->processor, 0, FALSE);
    ID3D11VideoContext_VideoProcessorSetStreamSourceRect(context, session->processor, 0, TRUE, &session->format.aperture);
    return true;
}

static bool bh_media_processor(BhMediaSession *session) {
    if (session->processor != NULL) {
        return true;
    }
    bh_gfx_lock();
    bool ready = bh_media_processor_locked(session);
    bh_gfx_unlock();
    return ready;
}

static bool bh_media_blit(BhMedia *media, ID3D11Texture2D *source, uint32_t slice, uint64_t pts_ns) {
    BhMediaSession *session = &media->session;
    ID3D11Texture2D *target = bh_publisher_begin(&media->publisher, session->format.width, session->format.height);
    if (target == NULL) {
        return false;
    }
    ID3D11VideoDevice *device = bh_gfx_video_device();
    ID3D11VideoContext *context = bh_gfx_video_context();
    if (device == NULL || context == NULL) {
        bh_publisher_end(&media->publisher, false, pts_ns, session->format.rotation);
        return false;
    }
    ID3D11VideoProcessorInputView *input = NULL;
    ID3D11VideoProcessorOutputView *output = NULL;
    D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC input_desc = {0};
    input_desc.ViewDimension = D3D11_VPIV_DIMENSION_TEXTURE2D;
    input_desc.Texture2D.ArraySlice = slice;
    D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC output_desc = {0};
    output_desc.ViewDimension = D3D11_VPOV_DIMENSION_TEXTURE2D;
    HRESULT result = ID3D11VideoDevice_CreateVideoProcessorInputView(device, (ID3D11Resource *)source, session->enumerator,
                                                                    &input_desc, &input);
    if (SUCCEEDED(result)) {
        result = ID3D11VideoDevice_CreateVideoProcessorOutputView(device, (ID3D11Resource *)target, session->enumerator,
                                                                  &output_desc, &output);
    }
    if (SUCCEEDED(result)) {
        D3D11_VIDEO_PROCESSOR_STREAM stream = {0};
        stream.Enable = TRUE;
        stream.pInputSurface = input;
        result = ID3D11VideoContext_VideoProcessorBlt(context, session->processor, output, 0, 1, &stream);
    }
    BH_RELEASE(input);
    BH_RELEASE(output);
    bh_publisher_end(&media->publisher, SUCCEEDED(result), pts_ns, session->format.rotation);
    if (FAILED(result)) {
        bh_win_fail("media frame conversion", result);
    }
    return SUCCEEDED(result);
}

typedef struct BhMediaPlanes {
    const BYTE *data;
    size_t pitch;
    size_t surface_rows;
    size_t length;
} BhMediaPlanes;

static bool bh_media_upload_planes(BhMediaSession *session, const BhMediaPlanes *planes) {
    size_t row = (size_t)session->format.coded_width * (session->format.pixels == DXGI_FORMAT_P010 ? 2u : 1u);
    size_t height = session->format.coded_height;
    size_t chroma_rows = (height + 1u) / 2u;
    if (height == 0u || row == 0u || planes->pitch < row || planes->length < row ||
        planes->surface_rows > SIZE_MAX - chroma_rows) {
        return false;
    }
    size_t total_rows = planes->surface_rows + chroma_rows;
    if (planes->pitch > (planes->length - row) / (total_rows - 1u)) {
        return false;
    }
    const BYTE *source = planes->data;
    BYTE *packed = NULL;
    if (planes->pitch != row || planes->surface_rows != height) {
        packed = (BYTE *)malloc(row * (height + chroma_rows));
        if (packed == NULL) {
            return false;
        }
        for (size_t line = 0; line < height; ++line) {
            memcpy(packed + line * row, planes->data + line * planes->pitch, row);
        }
        const BYTE *chroma = planes->data + planes->surface_rows * planes->pitch;
        for (size_t line = 0; line < chroma_rows; ++line) {
            memcpy(packed + (height + line) * row, chroma + line * planes->pitch, row);
        }
        source = packed;
    }
    bh_gfx_lock();
    ID3D11Device *device = bh_gfx_device();
    ID3D11DeviceContext *context = bh_gfx_context();
    if (session->upload == NULL && device != NULL) {
        D3D11_TEXTURE2D_DESC desc = {0};
        desc.Width = session->format.coded_width;
        desc.Height = session->format.coded_height;
        desc.MipLevels = 1;
        desc.ArraySize = 1;
        desc.Format = session->format.pixels;
        desc.SampleDesc.Count = 1;
        desc.Usage = D3D11_USAGE_DEFAULT;
        desc.BindFlags = D3D11_BIND_RENDER_TARGET;
        ID3D11Device_CreateTexture2D(device, &desc, NULL, &session->upload);
    }
    bool uploaded = session->upload != NULL && context != NULL;
    if (uploaded) {
        ID3D11DeviceContext_UpdateSubresource(context, (ID3D11Resource *)session->upload, 0, NULL, source, (UINT)row, 0);
    }
    bh_gfx_unlock();
    free(packed);
    return uploaded;
}

static bool bh_media_upload_surface(BhMediaSession *session, IMF2DBuffer *surface, size_t length) {
    BYTE *top = NULL;
    BYTE *start = NULL;
    LONG pitch = 0;
    DWORD capacity = 0u;
    IMF2DBuffer2 *sized = NULL;
    HRESULT result = IMF2DBuffer_QueryInterface(surface, &IID_IMF2DBuffer2, (void **)&sized);
    if (SUCCEEDED(result)) {
        result = IMF2DBuffer2_Lock2DSize(sized, MF2DBuffer_LockFlags_Read, &top, &pitch, &start, &capacity);
    } else {
        result = IMF2DBuffer_Lock2D(surface, &top, &pitch);
    }
    bool uploaded = false;
    if (SUCCEEDED(result)) {
        if (pitch > 0 && top != NULL) {
            size_t height = session->format.coded_height;
            size_t chroma_rows = (height + 1u) / 2u;
            BhMediaPlanes planes = {top, (size_t)pitch, height, length};
            if (sized != NULL) {
                if (start != NULL && top >= start && (size_t)(top - start) <= (size_t)capacity) {
                    planes.length = (size_t)capacity - (size_t)(top - start);
                    uploaded = bh_media_upload_planes(session, &planes);
                }
            } else {
                DWORD contiguous = 0u;
                size_t limit = length;
                if (SUCCEEDED(IMF2DBuffer_GetContiguousLength(surface, &contiguous)) && (size_t)contiguous < limit) {
                    limit = (size_t)contiguous;
                }
                size_t total_rows = height + chroma_rows;
                if (total_rows > 0u && (size_t)pitch <= SIZE_MAX / total_rows && (size_t)pitch * total_rows <= limit) {
                    planes.length = limit;
                    uploaded = bh_media_upload_planes(session, &planes);
                }
            }
        }
        if (sized != NULL) {
            IMF2DBuffer2_Unlock2D(sized);
        } else {
            IMF2DBuffer_Unlock2D(surface);
        }
    }
    BH_RELEASE(sized);
    return uploaded;
}

static bool bh_media_upload(BhMediaSession *session, IMFSample *sample) {
    IMFMediaBuffer *buffer = NULL;
    if (FAILED(IMFSample_ConvertToContiguousBuffer(sample, &buffer))) {
        return false;
    }
    bool uploaded = false;
    IMF2DBuffer *surface = NULL;
    BYTE *data = NULL;
    DWORD length = 0u;
    if (SUCCEEDED(IMFMediaBuffer_QueryInterface(buffer, &IID_IMF2DBuffer, (void **)&surface))) {
        if (SUCCEEDED(IMFMediaBuffer_GetCurrentLength(buffer, &length))) {
            uploaded = bh_media_upload_surface(session, surface, length);
        }
    } else if (SUCCEEDED(IMFMediaBuffer_Lock(buffer, &data, NULL, &length))) {
        size_t row = (size_t)session->format.coded_width * (session->format.pixels == DXGI_FORMAT_P010 ? 2u : 1u);
        size_t height = session->format.coded_height;
        size_t stride = session->format.stride;
        size_t total_rows = height + (height + 1u) / 2u;
        bool padded = stride > row && total_rows > 0u && stride <= SIZE_MAX / total_rows && stride * total_rows <= length;
        BhMediaPlanes planes = {data, padded ? stride : row, height, length};
        uploaded = bh_media_upload_planes(session, &planes);
        IMFMediaBuffer_Unlock(buffer);
    }
    BH_RELEASE(surface);
    IMFMediaBuffer_Release(buffer);
    return uploaded;
}

static void bh_media_show(BhMedia *media, uint64_t pts_ns) {
    BhMediaSession *session = &media->session;
    IMFMediaBuffer *buffer = NULL;
    if (!bh_media_processor(session) || FAILED(IMFSample_GetBufferByIndex(session->video.sample, 0, &buffer))) {
        return;
    }
    IMFDXGIBuffer *surface = NULL;
    ID3D11Texture2D *texture = NULL;
    UINT slice = 0u;
    bool hardware = SUCCEEDED(IMFMediaBuffer_QueryInterface(buffer, &IID_IMFDXGIBuffer, (void **)&surface)) &&
                    SUCCEEDED(IMFDXGIBuffer_GetResource(surface, &IID_ID3D11Texture2D, (void **)&texture)) &&
                    SUCCEEDED(IMFDXGIBuffer_GetSubresourceIndex(surface, &slice));
    bool shown = false;
    if (hardware) {
        shown = bh_media_blit(media, texture, slice, pts_ns);
    } else if (bh_media_upload(session, session->video.sample)) {
        shown = bh_media_blit(media, session->upload, 0u, pts_ns);
    }
    BH_RELEASE(texture);
    BH_RELEASE(surface);
    IMFMediaBuffer_Release(buffer);
    if (shown) {
        bh_publisher_report(&media->publisher, BH_SOURCE_STATE_ACTIVE, S_OK, hardware ? BH_DECODE_HARDWARE : 0u);
    }
}

static void bh_media_play_audio(BhMediaSession *session, double speed, uint64_t pts_ns) {
    IMFMediaBuffer *buffer = NULL;
    BYTE *data = NULL;
    DWORD length = 0u;
    if (FAILED(IMFSample_ConvertToContiguousBuffer(session->audio.sample, &buffer))) {
        return;
    }
    if (SUCCEEDED(IMFMediaBuffer_Lock(buffer, &data, NULL, &length))) {
        const float *pcm = (const float *)data;
        size_t frames = length / (BH_MEDIA_AUDIO_CHANNELS * sizeof(float));
        float *scaled = NULL;
        if (speed != 1.0 && frames != 0u) {
            size_t wanted = (size_t)((double)frames / speed);
            scaled = (float *)malloc((wanted + 1u) * BH_MEDIA_AUDIO_CHANNELS * sizeof(float));
            for (size_t i = 0; scaled != NULL && i < wanted; ++i) {
                double position = (double)i * speed;
                size_t left = (size_t)position;
                size_t right = left + 1u < frames ? left + 1u : left;
                float blend = (float)(position - (double)left);
                for (size_t channel = 0; channel < BH_MEDIA_AUDIO_CHANNELS; ++channel) {
                    float from = pcm[left * BH_MEDIA_AUDIO_CHANNELS + channel];
                    float to = pcm[right * BH_MEDIA_AUDIO_CHANNELS + channel];
                    scaled[i * BH_MEDIA_AUDIO_CHANNELS + channel] = from + (to - from) * blend;
                }
            }
            pcm = scaled;
            frames = scaled != NULL ? wanted : 0u;
        }
        bh_audio_feed_passive(session->audio_port, pcm, frames, BH_MEDIA_AUDIO_CHANNELS, pts_ns);
        free(scaled);
        IMFMediaBuffer_Unlock(buffer);
    }
    IMFMediaBuffer_Release(buffer);
}

static uint64_t bh_media_due_ns(const BhMediaTimeline *timeline, int64_t time_hns) {
    double offset = (double)(time_hns - timeline->anchor_hns) * 100.0 / timeline->speed;
    double due = (double)timeline->anchor_ns + offset;
    return due > 0.0 ? (uint64_t)due : 0u;
}

static void bh_media_anchor(BhMediaTimeline *timeline, int64_t time_hns, uint64_t now_ns) {
    timeline->anchored = true;
    timeline->anchor_hns = time_hns;
    timeline->anchor_ns = now_ns;
}

typedef struct BhMediaPlayer {
    BhMediaTimeline timeline;
    int64_t skip_hns;
    bool preview;
    bool finished;
    bool failed;
    bool delivered;
} BhMediaPlayer;

static void bh_media_jump(BhMedia *media, BhMediaPlayer *player, int64_t target_hns) {
    bh_media_rewind(&media->session, target_hns);
    player->skip_hns = target_hns;
    player->preview = true;
    player->finished = false;
    player->delivered = false;
    player->timeline.anchored = false;
}

static void bh_media_fail(BhMedia *media, BhMediaPlayer *player, HRESULT result) {
    player->failed = true;
    bh_publisher_blank(&media->publisher);
    bh_publisher_report(&media->publisher, BH_SOURCE_STATE_UNAVAILABLE, result, 0u);
}

static void bh_media_take_requests(BhMedia *media, BhMediaPlayer *player, BhMediaSettings *settings) {
    AcquireSRWLockExclusive(&media->lock);
    *settings = media->settings;
    BhMediaRequest request = media->request;
    memset(&media->request, 0, sizeof(media->request));
    ReleaseSRWLockExclusive(&media->lock);
    if (request.reopen) {
        bh_media_session_close(&media->session);
        bh_publisher_blank(&media->publisher);
        AcquireSRWLockExclusive(&media->publisher.lock);
        media->publisher.reported_state = 0u;
        ReleaseSRWLockExclusive(&media->publisher.lock);
        *player = (BhMediaPlayer){.timeline = {.speed = settings->speed}, .skip_hns = BH_MEDIA_NO_SKIP, .preview = true};
        HRESULT result = bh_media_session_open(&media->session, settings, &media->publisher, &media->worker);
        if (FAILED(result)) {
            bh_media_fail(media, player, result);
        }
    }
    if (!player->failed && (request.seek || (request.play && player->finished))) {
        bh_media_jump(media, player, request.seek ? request.seek_hns : 0);
    }
    if (settings->speed != player->timeline.speed) {
        player->timeline.speed = settings->speed;
        player->timeline.anchored = false;
    }
}

static bool bh_media_step(BhMedia *media, BhMediaPlayer *player, const BhMediaSettings *settings) {
    if (bh_worker_stopping(&media->worker)) {
        return false;
    }
    BhMediaSession *session = &media->session;
    bool active = atomic_load_explicit(&media->active, memory_order_acquire) != 0u;
    bool playing = active && !settings->paused && !player->finished && !player->failed;
    bool previewing = active && player->preview && !player->failed && session->video.present;
    if (!playing && !previewing) {
        player->timeline.anchored = false;
        return bh_worker_wait(&media->worker, UINT64_MAX);
    }
    HRESULT result = bh_media_fill(session, &session->video, (DWORD)MF_SOURCE_READER_FIRST_VIDEO_STREAM, player->skip_hns);
    if (SUCCEEDED(result) && playing) {
        result = bh_media_fill(session, &session->audio, (DWORD)MF_SOURCE_READER_FIRST_AUDIO_STREAM, player->skip_hns);
    }
    if (FAILED(result)) {
        bh_media_fail(media, player, result);
        return true;
    }
    BhMediaStream *next = session->video.sample != NULL ? &session->video : NULL;
    if (playing && session->audio.sample != NULL && (next == NULL || session->audio.time_hns < next->time_hns)) {
        next = &session->audio;
    }
    if (next == NULL) {
        player->preview = false;
        if (!playing) {
            return true;
        }
        if (!settings->loop || !player->delivered) {
            player->finished = true;
            return true;
        }
        int64_t end = session->video.end_hns > session->audio.end_hns ? session->video.end_hns : session->audio.end_hns;
        if (player->timeline.anchored) {
            uint64_t end_ns = bh_media_due_ns(&player->timeline, end);
            uint64_t now_ns = bh_now_ns();
            if (end_ns > now_ns + BH_MEDIA_EARLY_NS) {
                return bh_worker_wait(&media->worker, end_ns - now_ns);
            }
        }
        bh_media_rewind(session, 0);
        player->skip_hns = BH_MEDIA_NO_SKIP;
        player->delivered = false;
        player->timeline.anchored = false;
        return true;
    }
    uint64_t now = bh_now_ns();
    if (!player->timeline.anchored) {
        bh_media_anchor(&player->timeline, next->time_hns, now);
    }
    uint64_t due = bh_media_due_ns(&player->timeline, next->time_hns);
    uint64_t lead = next == &session->audio ? BH_MEDIA_AUDIO_LEAD_NS : 0u;
    if (playing && due > now + lead + BH_MEDIA_EARLY_NS) {
        return bh_worker_wait(&media->worker, due - now - lead);
    }
    if (now > due + BH_MEDIA_STALL_NS) {
        bh_media_anchor(&player->timeline, next->time_hns, now);
        due = now;
    }
    if (next == &session->video) {
        bh_media_show(media, due);
        player->preview = false;
    } else {
        bh_media_play_audio(session, settings->speed, due);
    }
    BH_RELEASE(next->sample);
    player->delivered = true;
    return bh_worker_wait(&media->worker, 0u);
}

static void bh_media_run(void *owner) {
    BhMedia *media = (BhMedia *)owner;
    CoInitializeEx(NULL, COINIT_MULTITHREADED);
    BhMediaPlayer player = {.skip_hns = BH_MEDIA_NO_SKIP, .preview = true};
    BhMediaSettings settings;
    AcquireSRWLockExclusive(&media->lock);
    player.timeline.speed = media->settings.speed;
    ReleaseSRWLockExclusive(&media->lock);
    do {
        bh_media_take_requests(media, &player, &settings);
    } while (bh_media_step(media, &player, &settings));
    bh_media_session_close(&media->session);
    CoUninitialize();
}

static void bh_media_dispose(void *owner) {
    BhMedia *media = (BhMedia *)owner;
    bh_media_session_close(&media->session);
    free(media);
}

static bool bh_media_apply(BhMediaSettings *settings, BhMediaRequest *request, const BhConfig *config) {
    BhMediaSettings next = *settings;
    BhMediaRequest wanted = *request;
    wchar_t path[BH_MEDIA_PATH_CAP];
    if (bh_config_text(config, "path") != NULL) {
        if (!bh_config_path(config, "path", path, BH_MEDIA_PATH_CAP) || path[0] == L'\0') {
            return false;
        }
        wanted.reopen = wanted.reopen || wcscmp(path, next.path) != 0;
        wmemcpy(next.path, path, wcslen(path) + 1u);
    }
    bool hardware = next.hardware;
    bh_config_flag(config, "hw_decode", &hardware);
    wanted.reopen = wanted.reopen || hardware != next.hardware;
    next.hardware = hardware;
    bh_config_flag(config, "loop", &next.loop);
    double speed = 0.0;
    if (bh_config_number(config, "speed", &speed)) {
        next.speed = speed < BH_MEDIA_MIN_SPEED ? BH_MEDIA_MIN_SPEED : speed > BH_MEDIA_MAX_SPEED ? BH_MEDIA_MAX_SPEED : speed;
    }
    double position = 0.0;
    if (bh_config_number(config, "seek_ms", &position) && position >= 0.0) {
        wanted.seek = true;
        wanted.seek_hns = (int64_t)((position < BH_MEDIA_MAX_SEEK_MS ? position : BH_MEDIA_MAX_SEEK_MS) * BH_MEDIA_HNS_PER_MS);
    }
    const char *action = bh_config_text(config, "action");
    if (action != NULL) {
        if (strcmp(action, "play") == 0) {
            next.paused = false;
            wanted.play = true;
        } else if (strcmp(action, "pause") == 0) {
            next.paused = true;
        } else if (strcmp(action, "restart") == 0) {
            next.paused = false;
            wanted.seek = true;
            wanted.seek_hns = 0;
        } else {
            return false;
        }
    }
    *settings = next;
    *request = wanted;
    return true;
}

static uint32_t bh_media_update(void *impl, const uint8_t *bytes, size_t len) {
    BhMedia *media = (BhMedia *)impl;
    BhConfig config;
    if (!bh_config_parse(bytes, len, &config)) {
        return 0u;
    }
    AcquireSRWLockExclusive(&media->lock);
    bool applied = bh_media_apply(&media->settings, &media->request, &config);
    ReleaseSRWLockExclusive(&media->lock);
    bh_config_free(&config);
    if (!applied) {
        bh_common_set_error("invalid media source update");
        return 0u;
    }
    bh_worker_wake(&media->worker);
    return 1u;
}

static void bh_media_set_active(void *impl, bool active) {
    BhMedia *media = (BhMedia *)impl;
    atomic_store_explicit(&media->active, active ? 1u : 0u, memory_order_release);
    bh_worker_wake(&media->worker);
}

static void bh_media_stop(void *impl) {
    BhMedia *media = (BhMedia *)impl;
    bh_publisher_retire(&media->publisher);
    bh_worker_stop(&media->worker);
}

static void bh_media_destroy(void *impl) {
    BhMedia *media = (BhMedia *)impl;
    bh_media_stop(media);
    bh_worker_close(&media->worker);
}

static void *bh_media_open(const BhSourceDesc *desc, const uint8_t *bytes, size_t len, uint32_t slot, uint64_t handle) {
    (void)desc;
    BhMedia *media = (BhMedia *)calloc(1, sizeof(BhMedia));
    if (media == NULL || !bh_worker_init(&media->worker, media, bh_media_run, bh_media_dispose)) {
        free(media);
        return NULL;
    }
    bh_publisher_init(&media->publisher, slot, handle, BH_TEXTURE_OPAQUE);
    InitializeSRWLock(&media->lock);
    atomic_store_explicit(&media->active, 1u, memory_order_relaxed);
    media->settings.hardware = true;
    media->settings.speed = 1.0;
    BhConfig config;
    bool applied = bh_config_parse(bytes, len, &config) && bh_media_apply(&media->settings, &media->request, &config);
    bh_config_free(&config);
    if (!applied || media->settings.path[0] == L'\0') {
        bh_common_set_error("media source needs a config with a path");
        bh_media_destroy(media);
        return NULL;
    }
    media->request.reopen = false;
    HRESULT result = bh_media_session_open(&media->session, &media->settings, &media->publisher, &media->worker);
    if (FAILED(result)) {
        bh_media_destroy(media);
        bh_win_fail("media source open", result);
        return NULL;
    }
    if (!bh_worker_start(&media->worker)) {
        bh_media_destroy(media);
        bh_common_set_error("media thread could not start");
        return NULL;
    }
    return media;
}

const BhSourceProvider bh_media_provider = {bh_media_open, bh_media_destroy, bh_media_update, bh_media_set_active, NULL, bh_media_stop};
