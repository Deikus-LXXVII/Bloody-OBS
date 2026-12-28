#include "bloody_host.h"

uint32_t bh_window_adopt(uint64_t ui_host, uint32_t flags) {
    (void)ui_host;
    (void)flags;
    return 0u;
}

uint32_t bh_window_release(uint64_t ui_host) {
    (void)ui_host;
    return 0u;
}

uint32_t bh_window_chrome(uint64_t ui_host, const BhWindowChrome *chrome) {
    (void)ui_host;
    (void)chrome;
    return 0u;
}

uint32_t bh_window_frame(uint64_t ui_host, BhRect *out_screen_rect) {
    (void)ui_host;
    (void)out_screen_rect;
    return 0u;
}

uint32_t bh_window_raise(uint64_t ui_host) {
    (void)ui_host;
    return 0u;
}
