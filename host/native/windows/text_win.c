#include <stdlib.h>
#include <string.h>
#include "win_internal.h"
#include "text_draw_win.h"

#define BH_TEXT_PATH_CAP 1024
#define BH_TEXT_BYTES_CAP 65536u
#define BH_TEXT_WATCH_NS 250000000ull
#define BH_TEXT_MIN_SIZE 1.0
#define BH_TEXT_MAX_SIZE 1024.0
#define BH_TEXT_MAX_OUTLINE 64.0

typedef struct BhText {
    BhPublisher publisher;
    BhWorker worker;
    SRWLOCK lock;
    BhTextStyle style;
    uint32_t box_width;
    uint32_t box_height;
    uint32_t chat_lines;
    char *text;
    wchar_t file[BH_TEXT_PATH_CAP];
    FILETIME written;
    uint64_t file_bytes;
} BhText;

static bool bh_text_file_changed(BhText *source) {
    WIN32_FILE_ATTRIBUTE_DATA data = {0};
    if (!GetFileAttributesExW(source->file, GetFileExInfoStandard, &data)) {
        memset(&data, 0, sizeof(data));
    }
    uint64_t bytes = ((uint64_t)data.nFileSizeHigh << 32) | data.nFileSizeLow;
    bool changed = bytes != source->file_bytes || CompareFileTime(&data.ftLastWriteTime, &source->written) != 0;
    source->written = data.ftLastWriteTime;
    source->file_bytes = bytes;
    return changed;
}

static char *bh_text_read_tail(const wchar_t *path) {
    HANDLE file = CreateFileW(path, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL, OPEN_EXISTING,
                              FILE_ATTRIBUTE_NORMAL, NULL);
    if (file == INVALID_HANDLE_VALUE) {
        return NULL;
    }
    LARGE_INTEGER size = {0};
    char *content = (char *)calloc(BH_TEXT_BYTES_CAP + 1u, 1u);
    DWORD read = 0u;
    if (content != NULL && GetFileSizeEx(file, &size)) {
        LARGE_INTEGER start = {0};
        start.QuadPart = size.QuadPart > BH_TEXT_BYTES_CAP ? size.QuadPart - BH_TEXT_BYTES_CAP : 0;
        if (!SetFilePointerEx(file, start, NULL, FILE_BEGIN) || !ReadFile(file, content, BH_TEXT_BYTES_CAP, &read, NULL)) {
            read = 0u;
        }
        content[read] = '\0';
        if (start.QuadPart == 0 && read >= 3u && memcmp(content, "\xef\xbb\xbf", 3u) == 0) {
            memmove(content, content + 3, read - 2u);
        }
    }
    CloseHandle(file);
    return content;
}

static const char *bh_text_last_lines(char *content, uint32_t lines) {
    size_t length = strlen(content);
    while (length != 0u && (content[length - 1u] == '\n' || content[length - 1u] == '\r')) {
        content[--length] = '\0';
    }
    if (lines == 0u) {
        return content;
    }
    uint32_t found = 0u;
    for (size_t at = length; at > 0u; --at) {
        if (content[at - 1u] == '\n' && ++found == lines) {
            return content + at;
        }
    }
    return content;
}

static bool bh_text_render_locked(BhText *source) {
    char *content = source->file[0] != L'\0' ? bh_text_read_tail(source->file)
                                             : _strdup(source->text != NULL ? source->text : "");
    bool readable = content != NULL;
    const char *visible = readable ? bh_text_last_lines(content, source->chat_lines) : "";
    int needed = MultiByteToWideChar(CP_UTF8, 0, visible, -1, NULL, 0);
    wchar_t *wide = (wchar_t *)calloc((size_t)needed + 1u, sizeof(wchar_t));
    bool drawn = false;
    if (wide != NULL && needed > 0) {
        MultiByteToWideChar(CP_UTF8, 0, visible, -1, wide, needed);
        uint32_t length = (uint32_t)(needed - 1);
        uint32_t width = 0u;
        uint32_t height = 0u;
        if (bh_text_measure(&source->style, wide, length, source->box_width, source->box_height, &width, &height)) {
            ID3D11Texture2D *target = bh_publisher_begin(&source->publisher, width, height);
            if (target != NULL) {
                drawn = bh_text_draw(target, &source->style, wide, length) != 0;
                bh_publisher_end(&source->publisher, drawn, bh_now_ns(), 0u);
            }
        }
    }
    free(wide);
    free(content);
    if (drawn) {
        bh_publisher_report(&source->publisher, readable ? BH_SOURCE_STATE_ACTIVE : BH_SOURCE_STATE_UNAVAILABLE, S_OK, 0u);
    } else {
        bh_common_set_error("text could not be rendered");
    }
    return drawn;
}

static void bh_text_run(void *owner) {
    BhText *source = (BhText *)owner;
    uint64_t pause_ns = 0u;
    while (bh_worker_wait(&source->worker, pause_ns)) {
        AcquireSRWLockExclusive(&source->lock);
        if (source->file[0] != L'\0' && bh_text_file_changed(source)) {
            bh_text_render_locked(source);
        }
        pause_ns = source->file[0] != L'\0' ? BH_TEXT_WATCH_NS : UINT64_MAX;
        ReleaseSRWLockExclusive(&source->lock);
    }
}

static void bh_text_dispose(void *owner) {
    BhText *source = (BhText *)owner;
    free(source->text);
    free(source);
}

static float bh_text_clamped(double value, double low, double high) {
    return (float)(value < low ? low : value > high ? high : value);
}

static bool bh_text_apply(BhText *source, const BhConfig *config) {
    const char *text = bh_config_text(config, "text");
    if (text != NULL) {
        char *copy = _strdup(text);
        if (copy == NULL) {
            return false;
        }
        free(source->text);
        source->text = copy;
        source->file[0] = L'\0';
    }
    if (bh_config_text(config, "file") != NULL) {
        if (!bh_config_path(config, "file", source->file, BH_TEXT_PATH_CAP)) {
            return false;
        }
        source->file_bytes = 0u;
        memset(&source->written, 0, sizeof(source->written));
    }
    if (bh_config_text(config, "font") != NULL && !bh_config_path(config, "font", source->style.font, BH_TEXT_FONT_CAP)) {
        return false;
    }
    double number = 0.0;
    if (bh_config_number(config, "size", &number)) {
        source->style.size = bh_text_clamped(number, BH_TEXT_MIN_SIZE, BH_TEXT_MAX_SIZE);
    }
    if (bh_config_number(config, "outline_px", &number)) {
        source->style.outline_px = bh_text_clamped(number, 0.0, BH_TEXT_MAX_OUTLINE);
    }
    if (bh_config_number(config, "chat_log", &number)) {
        source->chat_lines = (uint32_t)bh_text_clamped(number, 0.0, 1000.0);
    }
    bh_config_color(config, "color", &source->style.color);
    bh_config_color(config, "outline_color", &source->style.outline_color);
    bh_config_color(config, "shadow_color", &source->style.shadow_color);
    bool flag = false;
    if (bh_config_flag(config, "shadow", &flag)) {
        source->style.shadow = flag;
    }
    if (bh_config_flag(config, "bold", &flag)) {
        source->style.bold = flag;
    }
    if (bh_config_flag(config, "italic", &flag)) {
        source->style.italic = flag;
    }
    const char *align = bh_config_text(config, "align");
    if (align != NULL) {
        source->style.align = strcmp(align, "center") == 0  ? BH_TEXT_ALIGN_CENTER
                              : strcmp(align, "right") == 0 ? BH_TEXT_ALIGN_RIGHT
                                                            : BH_TEXT_ALIGN_LEFT;
    }
    return true;
}

static uint32_t bh_text_update(void *impl, const uint8_t *bytes, size_t len) {
    BhText *source = (BhText *)impl;
    BhConfig config;
    if (!bh_config_parse(bytes, len, &config)) {
        return 0u;
    }
    AcquireSRWLockExclusive(&source->lock);
    bool applied = bh_text_apply(source, &config);
    if (applied && source->file[0] != L'\0') {
        bh_text_file_changed(source);
    }
    applied = applied && bh_text_render_locked(source);
    ReleaseSRWLockExclusive(&source->lock);
    bh_config_free(&config);
    bh_worker_wake(&source->worker);
    return applied ? 1u : 0u;
}

static void bh_text_destroy(void *impl) {
    BhText *source = (BhText *)impl;
    bh_publisher_retire(&source->publisher);
    bh_worker_close(&source->worker);
}

static void *bh_text_open(const BhSourceDesc *desc, const uint8_t *bytes, size_t len, uint32_t slot, uint64_t handle) {
    BhText *source = (BhText *)calloc(1, sizeof(BhText));
    if (source == NULL || !bh_worker_init(&source->worker, source, bh_text_run, bh_text_dispose)) {
        free(source);
        return NULL;
    }
    bh_publisher_init(&source->publisher, slot, handle, BH_TEXTURE_PREMULTIPLIED);
    InitializeSRWLock(&source->lock);
    wcscpy(source->style.font, L"Segoe UI");
    source->style.size = 48.0f;
    source->style.color = 0xffffffffu;
    source->style.outline_color = 0x000000ffu;
    source->style.shadow_color = 0x000000a0u;
    source->box_width = desc->w;
    source->box_height = desc->h;
    if (!bh_text_update(source, bytes, len) || !bh_worker_start(&source->worker)) {
        bh_text_destroy(source);
        return NULL;
    }
    return source;
}

const BhSourceProvider bh_text_provider = {bh_text_open, bh_text_destroy, bh_text_update, NULL, NULL};
