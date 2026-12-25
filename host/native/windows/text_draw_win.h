#ifndef BLOODY_HOST_TEXT_DRAW_WIN_H
#define BLOODY_HOST_TEXT_DRAW_WIN_H

#include <d3d11.h>
#include <stdint.h>

#define BH_TEXT_FONT_CAP 128
#define BH_TEXT_ALIGN_LEFT 0u
#define BH_TEXT_ALIGN_CENTER 1u
#define BH_TEXT_ALIGN_RIGHT 2u

typedef struct BhTextStyle {
    wchar_t font[BH_TEXT_FONT_CAP];
    float size;
    float outline_px;
    uint32_t color;
    uint32_t outline_color;
    uint32_t shadow_color;
    uint32_t align;
    uint32_t bold;
    uint32_t italic;
    uint32_t shadow;
} BhTextStyle;

#ifdef __cplusplus
extern "C" {
#endif

int bh_text_measure(const BhTextStyle *style, const wchar_t *text, uint32_t length, uint32_t box_width, uint32_t box_height,
                    uint32_t *width_out, uint32_t *height_out);
int bh_text_draw(ID3D11Texture2D *texture, const BhTextStyle *style, const wchar_t *text, uint32_t length);

#ifdef __cplusplus
}
#endif

#endif
