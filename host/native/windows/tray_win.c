#include "bloody_host.h"

uint32_t bh_tray_open(const uint8_t *tooltip_utf8, size_t tooltip_len) {
    (void)tooltip_utf8;
    (void)tooltip_len;
    return 0u;
}

uint32_t bh_tray_update(const BhTrayItem *items, size_t count) {
    (void)items;
    (void)count;
    return 0u;
}

void bh_tray_close(void) {
}
