#include <d2d1.h>
#include <d2d1_1.h>
#include <dwrite.h>
#include <math.h>
#include "text_draw_win.h"

namespace {

const float BH_TEXT_UNBOUNDED = 8192.0f;

template <typename T> void release(T *&object) {
    if (object != nullptr) {
        object->Release();
        object = nullptr;
    }
}

struct Factories {
    ID2D1Factory *drawing = nullptr;
    IDWriteFactory *writing = nullptr;

    Factories() {
        D2D1CreateFactory(D2D1_FACTORY_TYPE_MULTI_THREADED, __uuidof(ID2D1Factory), nullptr,
                          reinterpret_cast<void **>(&drawing));
        DWriteCreateFactory(DWRITE_FACTORY_TYPE_SHARED, __uuidof(IDWriteFactory), reinterpret_cast<IUnknown **>(&writing));
    }

    bool ready() const { return drawing != nullptr && writing != nullptr; }
};

const Factories &factories() {
    static Factories instance;
    return instance;
}

float shadow_offset(const BhTextStyle &style) {
    float offset = style.size / 16.0f;
    return style.shadow != 0u ? (offset > 2.0f ? offset : 2.0f) : 0.0f;
}

float padding(const BhTextStyle &style) {
    return ceilf(style.outline_px + shadow_offset(style)) + 2.0f;
}

D2D1_COLOR_F color_of(uint32_t rgba) {
    return D2D1::ColorF(static_cast<float>((rgba >> 24) & 0xffu) / 255.0f, static_cast<float>((rgba >> 16) & 0xffu) / 255.0f,
                        static_cast<float>((rgba >> 8) & 0xffu) / 255.0f, static_cast<float>(rgba & 0xffu) / 255.0f);
}

IDWriteTextLayout *create_layout(const BhTextStyle &style, const wchar_t *text, uint32_t length, float width) {
    IDWriteTextFormat *format = nullptr;
    IDWriteTextLayout *layout = nullptr;
    HRESULT result = factories().writing->CreateTextFormat(
        style.font, nullptr, style.bold != 0u ? DWRITE_FONT_WEIGHT_BOLD : DWRITE_FONT_WEIGHT_NORMAL,
        style.italic != 0u ? DWRITE_FONT_STYLE_ITALIC : DWRITE_FONT_STYLE_NORMAL, DWRITE_FONT_STRETCH_NORMAL, style.size, L"",
        &format);
    if (SUCCEEDED(result)) {
        format->SetTextAlignment(style.align == BH_TEXT_ALIGN_CENTER  ? DWRITE_TEXT_ALIGNMENT_CENTER
                                 : style.align == BH_TEXT_ALIGN_RIGHT ? DWRITE_TEXT_ALIGNMENT_TRAILING
                                                                      : DWRITE_TEXT_ALIGNMENT_LEADING);
        factories().writing->CreateTextLayout(text, length, format, width, BH_TEXT_UNBOUNDED, &layout);
    }
    release(format);
    return layout;
}

class OutlineRenderer final : public IDWriteTextRenderer {
  public:
    OutlineRenderer(ID2D1RenderTarget *target, ID2D1Brush *brush, ID2D1StrokeStyle *stroke, float width)
        : target_(target), brush_(brush), stroke_(stroke), width_(width) {}

    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID id, void **out) noexcept override {
        if (id == __uuidof(IUnknown) || id == __uuidof(IDWritePixelSnapping) || id == __uuidof(IDWriteTextRenderer)) {
            *out = this;
            return S_OK;
        }
        *out = nullptr;
        return E_NOINTERFACE;
    }
    ULONG STDMETHODCALLTYPE AddRef() noexcept override { return 1u; }
    ULONG STDMETHODCALLTYPE Release() noexcept override { return 1u; }
    HRESULT STDMETHODCALLTYPE IsPixelSnappingDisabled(void *, BOOL *disabled) noexcept override {
        *disabled = FALSE;
        return S_OK;
    }
    HRESULT STDMETHODCALLTYPE GetCurrentTransform(void *, DWRITE_MATRIX *transform) noexcept override {
        *transform = {1.0f, 0.0f, 0.0f, 1.0f, 0.0f, 0.0f};
        return S_OK;
    }
    HRESULT STDMETHODCALLTYPE GetPixelsPerDip(void *, FLOAT *pixels) noexcept override {
        *pixels = 1.0f;
        return S_OK;
    }
    HRESULT STDMETHODCALLTYPE DrawGlyphRun(void *, FLOAT x, FLOAT y, DWRITE_MEASURING_MODE, DWRITE_GLYPH_RUN const *run,
                                           DWRITE_GLYPH_RUN_DESCRIPTION const *, IUnknown *) noexcept override {
        ID2D1PathGeometry *geometry = nullptr;
        ID2D1GeometrySink *sink = nullptr;
        ID2D1TransformedGeometry *placed = nullptr;
        HRESULT result = factories().drawing->CreatePathGeometry(&geometry);
        if (SUCCEEDED(result)) {
            result = geometry->Open(&sink);
        }
        if (SUCCEEDED(result)) {
            result = run->fontFace->GetGlyphRunOutline(run->fontEmSize, run->glyphIndices, run->glyphAdvances, run->glyphOffsets,
                                                       run->glyphCount, run->isSideways, (run->bidiLevel & 1u) != 0u, sink);
            HRESULT closed = sink->Close();
            result = SUCCEEDED(result) ? closed : result;
        }
        if (SUCCEEDED(result)) {
            result = factories().drawing->CreateTransformedGeometry(geometry, D2D1::Matrix3x2F::Translation(x, y), &placed);
        }
        if (SUCCEEDED(result)) {
            target_->DrawGeometry(placed, brush_, width_, stroke_);
        }
        release(placed);
        release(sink);
        release(geometry);
        return result;
    }
    HRESULT STDMETHODCALLTYPE DrawUnderline(void *, FLOAT, FLOAT, DWRITE_UNDERLINE const *, IUnknown *) noexcept override {
        return S_OK;
    }
    HRESULT STDMETHODCALLTYPE DrawStrikethrough(void *, FLOAT, FLOAT, DWRITE_STRIKETHROUGH const *, IUnknown *) noexcept override {
        return S_OK;
    }
    HRESULT STDMETHODCALLTYPE DrawInlineObject(void *, FLOAT, FLOAT, IDWriteInlineObject *, BOOL, BOOL, IUnknown *) noexcept override {
        return S_OK;
    }

  private:
    ID2D1RenderTarget *target_;
    ID2D1Brush *brush_;
    ID2D1StrokeStyle *stroke_;
    float width_;
};

void paint(ID2D1RenderTarget *target, ID2D1SolidColorBrush *brush, ID2D1StrokeStyle *stroke, IDWriteTextLayout *layout,
           const BhTextStyle &style) {
    float pad = padding(style);
    float offset = shadow_offset(style);
    D2D1_DRAW_TEXT_OPTIONS options = D2D1_DRAW_TEXT_OPTIONS_ENABLE_COLOR_FONT;
    if (style.shadow != 0u) {
        brush->SetColor(color_of(style.shadow_color));
        D2D1_POINT_2F origin = D2D1::Point2F(pad + offset, pad + offset);
        if (style.outline_px > 0.0f) {
            OutlineRenderer renderer(target, brush, stroke, style.outline_px * 2.0f);
            layout->Draw(nullptr, &renderer, origin.x, origin.y);
        }
        target->DrawTextLayout(origin, layout, brush, D2D1_DRAW_TEXT_OPTIONS_NONE);
    }
    if (style.outline_px > 0.0f) {
        brush->SetColor(color_of(style.outline_color));
        OutlineRenderer renderer(target, brush, stroke, style.outline_px * 2.0f);
        layout->Draw(nullptr, &renderer, pad, pad);
    }
    brush->SetColor(color_of(style.color));
    target->DrawTextLayout(D2D1::Point2F(pad, pad), layout, brush, options);
}

}

extern "C" int bh_text_measure(const BhTextStyle *style, const wchar_t *text, uint32_t length, uint32_t box_width,
                               uint32_t box_height, uint32_t *width_out, uint32_t *height_out) {
    if (!factories().ready()) {
        return 0;
    }
    float pad = padding(*style);
    float inner = box_width != 0u ? static_cast<float>(box_width) - 2.0f * pad : BH_TEXT_UNBOUNDED;
    IDWriteTextLayout *layout = create_layout(*style, text, length, inner > 1.0f ? inner : 1.0f);
    if (layout == nullptr) {
        return 0;
    }
    if (box_width == 0u) {
        layout->SetWordWrapping(DWRITE_WORD_WRAPPING_NO_WRAP);
    }
    DWRITE_TEXT_METRICS metrics = {};
    HRESULT result = layout->GetMetrics(&metrics);
    release(layout);
    if (FAILED(result)) {
        return 0;
    }
    float width = box_width != 0u ? static_cast<float>(box_width) : ceilf(metrics.widthIncludingTrailingWhitespace) + 2.0f * pad;
    float height = box_height != 0u ? static_cast<float>(box_height) : ceilf(metrics.height) + 2.0f * pad;
    *width_out = static_cast<uint32_t>(width < 1.0f ? 1.0f : width > BH_TEXT_UNBOUNDED ? BH_TEXT_UNBOUNDED : width);
    *height_out = static_cast<uint32_t>(height < 1.0f ? 1.0f : height > BH_TEXT_UNBOUNDED ? BH_TEXT_UNBOUNDED : height);
    return 1;
}

extern "C" int bh_text_draw(ID3D11Texture2D *texture, const BhTextStyle *style, const wchar_t *text, uint32_t length) {
    if (!factories().ready()) {
        return 0;
    }
    D3D11_TEXTURE2D_DESC desc;
    texture->GetDesc(&desc);
    float inner = static_cast<float>(desc.Width) - 2.0f * padding(*style);
    IDXGISurface *surface = nullptr;
    ID2D1RenderTarget *target = nullptr;
    ID2D1SolidColorBrush *brush = nullptr;
    ID2D1StrokeStyle *stroke = nullptr;
    IDWriteTextLayout *layout = create_layout(*style, text, length, inner > 1.0f ? inner : 1.0f);
    HRESULT result = layout != nullptr ? texture->QueryInterface(__uuidof(IDXGISurface), reinterpret_cast<void **>(&surface))
                                       : E_FAIL;
    if (SUCCEEDED(result)) {
        D2D1_RENDER_TARGET_PROPERTIES properties = D2D1::RenderTargetProperties(
            D2D1_RENDER_TARGET_TYPE_DEFAULT, D2D1::PixelFormat(DXGI_FORMAT_B8G8R8A8_UNORM, D2D1_ALPHA_MODE_PREMULTIPLIED), 96.0f,
            96.0f);
        result = factories().drawing->CreateDxgiSurfaceRenderTarget(surface, &properties, &target);
    }
    if (SUCCEEDED(result)) {
        result = target->CreateSolidColorBrush(color_of(style->color), &brush);
    }
    if (SUCCEEDED(result)) {
        D2D1_STROKE_STYLE_PROPERTIES round = D2D1::StrokeStyleProperties(D2D1_CAP_STYLE_ROUND, D2D1_CAP_STYLE_ROUND,
                                                                         D2D1_CAP_STYLE_ROUND, D2D1_LINE_JOIN_ROUND);
        result = factories().drawing->CreateStrokeStyle(round, nullptr, 0u, &stroke);
    }
    if (SUCCEEDED(result)) {
        target->SetTextAntialiasMode(D2D1_TEXT_ANTIALIAS_MODE_GRAYSCALE);
        target->BeginDraw();
        target->Clear(D2D1::ColorF(0.0f, 0.0f, 0.0f, 0.0f));
        paint(target, brush, stroke, layout, *style);
        result = target->EndDraw();
    }
    release(stroke);
    release(brush);
    release(target);
    release(surface);
    release(layout);
    return SUCCEEDED(result) ? 1 : 0;
}
