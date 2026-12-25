#include <stdlib.h>
#include <string.h>
#include "win_internal.h"

#define BH_CONFIG_LIMIT (1u << 20)

typedef struct BhJsonCursor {
    const char *at;
    const char *end;
    char *out;
} BhJsonCursor;

static void bh_json_skip(BhJsonCursor *cursor) {
    while (cursor->at < cursor->end && (*cursor->at == ' ' || *cursor->at == '\t' || *cursor->at == '\r' || *cursor->at == '\n')) {
        cursor->at += 1;
    }
}

static bool bh_json_take(BhJsonCursor *cursor, char wanted) {
    bh_json_skip(cursor);
    if (cursor->at >= cursor->end || *cursor->at != wanted) {
        return false;
    }
    cursor->at += 1;
    return true;
}

static bool bh_json_hex(BhJsonCursor *cursor, uint32_t *value_out) {
    if (cursor->end - cursor->at < 4) {
        return false;
    }
    uint32_t value = 0u;
    for (int i = 0; i < 4; ++i) {
        char digit = *cursor->at++;
        uint32_t part = digit >= '0' && digit <= '9'   ? (uint32_t)(digit - '0')
                        : digit >= 'a' && digit <= 'f' ? (uint32_t)(digit - 'a' + 10)
                        : digit >= 'A' && digit <= 'F' ? (uint32_t)(digit - 'A' + 10)
                                                       : 16u;
        if (part == 16u) {
            return false;
        }
        value = value * 16u + part;
    }
    *value_out = value;
    return true;
}

static void bh_json_put_code_point(BhJsonCursor *cursor, uint32_t point) {
    if (point < 0x80u) {
        *cursor->out++ = (char)point;
    } else if (point < 0x800u) {
        *cursor->out++ = (char)(0xc0u | (point >> 6));
        *cursor->out++ = (char)(0x80u | (point & 0x3fu));
    } else if (point < 0x10000u) {
        *cursor->out++ = (char)(0xe0u | (point >> 12));
        *cursor->out++ = (char)(0x80u | ((point >> 6) & 0x3fu));
        *cursor->out++ = (char)(0x80u | (point & 0x3fu));
    } else {
        *cursor->out++ = (char)(0xf0u | (point >> 18));
        *cursor->out++ = (char)(0x80u | ((point >> 12) & 0x3fu));
        *cursor->out++ = (char)(0x80u | ((point >> 6) & 0x3fu));
        *cursor->out++ = (char)(0x80u | (point & 0x3fu));
    }
}

static bool bh_json_unicode_escape(BhJsonCursor *cursor) {
    uint32_t point = 0u;
    if (!bh_json_hex(cursor, &point)) {
        return false;
    }
    if (point >= 0xd800u && point < 0xdc00u) {
        uint32_t low = 0u;
        if (cursor->end - cursor->at < 6 || cursor->at[0] != '\\' || cursor->at[1] != 'u') {
            return false;
        }
        cursor->at += 2;
        if (!bh_json_hex(cursor, &low) || low < 0xdc00u || low > 0xdfffu) {
            return false;
        }
        point = 0x10000u + ((point - 0xd800u) << 10) + (low - 0xdc00u);
    } else if (point == 0u || (point >= 0xdc00u && point <= 0xdfffu)) {
        return false;
    }
    bh_json_put_code_point(cursor, point);
    return true;
}

static const char *bh_json_string(BhJsonCursor *cursor) {
    if (!bh_json_take(cursor, '"')) {
        return NULL;
    }
    const char *text = cursor->out;
    while (cursor->at < cursor->end && *cursor->at != '"') {
        char next = *cursor->at++;
        if (next != '\\') {
            if ((unsigned char)next < 0x20u) {
                return NULL;
            }
            *cursor->out++ = next;
            continue;
        }
        if (cursor->at >= cursor->end) {
            return NULL;
        }
        char escaped = *cursor->at++;
        if (escaped == 'u') {
            if (!bh_json_unicode_escape(cursor)) {
                return NULL;
            }
            continue;
        }
        const char *from = "\"\\/bfnrt";
        const char *to = "\"\\/\b\f\n\r\t";
        const char *match = escaped != '\0' ? strchr(from, escaped) : NULL;
        if (match == NULL) {
            return NULL;
        }
        *cursor->out++ = to[match - from];
    }
    if (!bh_json_take(cursor, '"')) {
        return NULL;
    }
    *cursor->out++ = '\0';
    return text;
}

static const char *bh_json_digits(const char *at) {
    while (*at >= '0' && *at <= '9') {
        at += 1;
    }
    return at;
}

static bool bh_json_is_number(const char *text) {
    const char *at = *text == '-' ? text + 1 : text;
    if (*at < '0' || *at > '9') {
        return false;
    }
    at = *at == '0' ? at + 1 : bh_json_digits(at);
    if (*at == '.') {
        const char *end = bh_json_digits(at + 1);
        if (end == at + 1) {
            return false;
        }
        at = end;
    }
    if (*at == 'e' || *at == 'E') {
        at += at[1] == '+' || at[1] == '-' ? 2 : 1;
        const char *end = bh_json_digits(at);
        if (end == at) {
            return false;
        }
        at = end;
    }
    return *at == '\0';
}

static const char *bh_json_scalar(BhJsonCursor *cursor) {
    bh_json_skip(cursor);
    if (cursor->at < cursor->end && *cursor->at == '"') {
        return bh_json_string(cursor);
    }
    const char *text = cursor->out;
    while (cursor->at < cursor->end && strchr(",} \t\r\n", *cursor->at) == NULL) {
        if (*cursor->at == '{' || *cursor->at == '[') {
            return NULL;
        }
        *cursor->out++ = *cursor->at++;
    }
    if (cursor->out == text) {
        return NULL;
    }
    *cursor->out++ = '\0';
    bool literal = strcmp(text, "true") == 0 || strcmp(text, "false") == 0 || strcmp(text, "null") == 0;
    return literal || bh_json_is_number(text) ? text : NULL;
}

static bool bh_config_add(BhConfig *config, const char *key, const char *value) {
    if (key == NULL || value == NULL || config->count >= BH_CONFIG_ENTRIES) {
        return false;
    }
    config->keys[config->count] = key;
    config->values[config->count] = value;
    config->count += 1u;
    return true;
}

static bool bh_config_parse_json(BhJsonCursor *cursor, BhConfig *config) {
    if (!bh_json_take(cursor, '{')) {
        return false;
    }
    if (bh_json_take(cursor, '}')) {
        return true;
    }
    do {
        const char *key = bh_json_string(cursor);
        if (key == NULL || !bh_json_take(cursor, ':') || !bh_config_add(config, key, bh_json_scalar(cursor))) {
            return false;
        }
    } while (bh_json_take(cursor, ','));
    return bh_json_take(cursor, '}');
}

static bool bh_config_parse_lines(char *text, BhConfig *config) {
    char *line = text;
    while (line != NULL) {
        char *next = strchr(line, '\n');
        if (next != NULL) {
            *next++ = '\0';
        }
        size_t length = strlen(line);
        if (length != 0u && line[length - 1u] == '\r') {
            line[length - 1u] = '\0';
        }
        if (line[0] != '\0') {
            char *separator = strchr(line, '=');
            if (separator == NULL) {
                return false;
            }
            *separator = '\0';
            if (!bh_config_add(config, line, separator + 1)) {
                return false;
            }
        }
        line = next;
    }
    return true;
}

bool bh_config_parse(const uint8_t *bytes, size_t len, BhConfig *config) {
    memset(config, 0, sizeof(*config));
    if (bytes == NULL || len == 0u) {
        return true;
    }
    if (len > BH_CONFIG_LIMIT) {
        bh_common_set_error("source config is too large");
        return false;
    }
    if (memchr(bytes, 0, len) != NULL) {
        bh_common_set_error("source config contains a NUL byte");
        return false;
    }
    config->storage = (char *)calloc(len * 2u + 2u, 1u);
    if (config->storage == NULL) {
        return false;
    }
    size_t first = 0u;
    while (first < len && (bytes[first] == ' ' || bytes[first] == '\t' || bytes[first] == '\r' || bytes[first] == '\n')) {
        first += 1u;
    }
    bool parsed = false;
    if (first < len && bytes[first] == '{') {
        BhJsonCursor cursor = {(const char *)bytes, (const char *)bytes + len, config->storage};
        parsed = bh_config_parse_json(&cursor, config);
        bh_json_skip(&cursor);
        parsed = parsed && cursor.at == cursor.end;
    } else {
        memcpy(config->storage, bytes, len);
        parsed = bh_config_parse_lines(config->storage, config);
    }
    if (!parsed) {
        bh_config_free(config);
        bh_common_set_error("source config is neither flat JSON nor key=value lines");
    }
    return parsed;
}

void bh_config_free(BhConfig *config) {
    free(config->storage);
    memset(config, 0, sizeof(*config));
}

const char *bh_config_text(const BhConfig *config, const char *key) {
    for (uint32_t i = config->count; i > 0u; --i) {
        if (strcmp(config->keys[i - 1u], key) == 0) {
            return config->values[i - 1u];
        }
    }
    return NULL;
}

bool bh_config_number(const BhConfig *config, const char *key, double *value_out) {
    const char *text = bh_config_text(config, key);
    if (text == NULL) {
        return false;
    }
    char *end = NULL;
    double value = strtod(text, &end);
    if (end == text || *end != '\0' || !(value >= -1.0e15 && value <= 1.0e15)) {
        return false;
    }
    *value_out = value;
    return true;
}

bool bh_config_flag(const BhConfig *config, const char *key, bool *value_out) {
    const char *text = bh_config_text(config, key);
    if (text == NULL) {
        return false;
    }
    bool on = strcmp(text, "1") == 0 || strcmp(text, "true") == 0;
    if (!on && strcmp(text, "0") != 0 && strcmp(text, "false") != 0) {
        return false;
    }
    *value_out = on;
    return true;
}

bool bh_config_color(const BhConfig *config, const char *key, uint32_t *rgba_out) {
    const char *text = bh_config_text(config, key);
    if (text == NULL || text[0] != '#') {
        return false;
    }
    size_t digits = strlen(text + 1);
    if ((digits != 6u && digits != 8u) || strspn(text + 1, "0123456789abcdefABCDEF") != digits) {
        return false;
    }
    uint32_t value = (uint32_t)strtoul(text + 1, NULL, 16);
    *rgba_out = digits == 6u ? (value << 8) | 0xffu : value;
    return true;
}

bool bh_config_path(const BhConfig *config, const char *key, wchar_t *path_out, int cap) {
    const char *text = bh_config_text(config, key);
    if (text == NULL || cap <= 0) {
        return false;
    }
    if (text[0] == '\0') {
        path_out[0] = L'\0';
        return true;
    }
    return MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, text, -1, path_out, cap) > 0;
}
