#include <string.h>
#import "mac_internal.h"

bool bh_mac_holds_nul(NSString *text) {
    return text != nil && [text rangeOfString:@"\0" options:NSLiteralSearch].location != NSNotFound;
}

static NSString *bh_mac_unescape_text(NSString *value) {
    NSMutableString *result = [NSMutableString stringWithCapacity:value.length];
    for (NSUInteger index = 0; index < value.length; ++index) {
        unichar character = [value characterAtIndex:index];
        unichar next = index + 1u < value.length ? [value characterAtIndex:index + 1u] : 0;
        if (character == '\\' && (next == 'n' || next == '\\')) {
            [result appendString:next == 'n' ? @"\n" : @"\\"];
            ++index;
        } else {
            [result appendFormat:@"%C", character];
        }
    }
    return result;
}

static NSDictionary<NSString *, NSString *> *bh_mac_parse_json_settings(NSString *text) {
    id parsed = [NSJSONSerialization JSONObjectWithData:[text dataUsingEncoding:NSUTF8StringEncoding] options:0 error:NULL];
    if (![parsed isKindOfClass:NSDictionary.class]) {
        bh_common_set_error("source config is not a valid JSON object");
        return nil;
    }
    NSMutableDictionary<NSString *, NSString *> *settings = [NSMutableDictionary dictionary];
    for (NSString *key in (NSDictionary *)parsed) {
        id value = ((NSDictionary *)parsed)[key];
        if (bh_mac_holds_nul(key) || ([value isKindOfClass:NSString.class] && bh_mac_holds_nul(value))) {
            bh_common_set_error("source config must not contain NUL characters");
            return nil;
        }
        if ([value isKindOfClass:NSString.class]) {
            settings[key] = value;
        } else if ([value isKindOfClass:NSNumber.class]) {
            settings[key] = [value stringValue];
        } else {
            bh_common_set_error("source config values must be strings, numbers or booleans");
            return nil;
        }
    }
    return settings;
}

static NSDictionary<NSString *, NSString *> *bh_mac_parse_line_settings(NSString *text) {
    NSMutableDictionary<NSString *, NSString *> *settings = [NSMutableDictionary dictionary];
    for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
        NSString *entry = [line hasSuffix:@"\r"] ? [line substringToIndex:line.length - 1u] : line;
        if (entry.length == 0u) {
            continue;
        }
        NSRange split = [entry rangeOfString:@"="];
        if (split.location == NSNotFound || split.location == 0u) {
            bh_common_set_error("source config lines must be key=value");
            return nil;
        }
        NSString *key = [[entry substringToIndex:split.location]
            stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        NSString *value = [entry substringFromIndex:NSMaxRange(split)];
        if (key.length == 0u) {
            bh_common_set_error("source config lines must be key=value");
            return nil;
        }
        settings[key] = [key isEqualToString:@"text"] ? bh_mac_unescape_text(value) : value;
    }
    return settings;
}

NSDictionary<NSString *, NSString *> *bh_mac_parse_settings(const uint8_t *config, size_t length) {
    if (length == 0u) {
        return @{};
    }
    if (config == NULL || memchr(config, '\0', length) != NULL) {
        bh_common_set_error("source config is missing or contains NUL bytes");
        return nil;
    }
    NSString *text = [[NSString alloc] initWithBytes:config length:length encoding:NSUTF8StringEncoding];
    if (text == nil) {
        bh_common_set_error("source config is not valid UTF-8");
        return nil;
    }
    NSString *trimmed = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return [trimmed hasPrefix:@"{"] ? bh_mac_parse_json_settings(trimmed) : bh_mac_parse_line_settings(text);
}

double bh_mac_setting_number(NSDictionary<NSString *, NSString *> *settings, NSString *key, double fallback) {
    NSString *value = settings[key];
    if (value == nil) {
        return fallback;
    }
    NSScanner *scanner = [NSScanner scannerWithString:value];
    double number = 0.0;
    return [scanner scanDouble:&number] && scanner.atEnd && isfinite(number) ? number : fallback;
}

bool bh_mac_setting_flag(NSDictionary<NSString *, NSString *> *settings, NSString *key, bool fallback) {
    NSString *value = settings[key].lowercaseString;
    if (value == nil) {
        return fallback;
    }
    if ([@[@"1", @"true", @"yes"] containsObject:value]) {
        return true;
    }
    return [@[@"0", @"false", @"no"] containsObject:value] ? false : fallback;
}

static NSString *bh_mac_local_file_url_path(NSString *value) {
    if ([value rangeOfString:@"%00" options:NSCaseInsensitiveSearch].location != NSNotFound) {
        return nil;
    }
    NSURL *url = [NSURL URLWithString:value];
    NSString *host = url.host;
    bool local = host.length == 0u || [host caseInsensitiveCompare:@"localhost"] == NSOrderedSame;
    return local && !bh_mac_holds_nul(url.path) ? url.path : nil;
}

NSString *bh_mac_setting_path(NSDictionary<NSString *, NSString *> *settings, NSString *key) {
    NSString *value = settings[key];
    if (value.length == 0u || bh_mac_holds_nul(value)) {
        return nil;
    }
    if ([value hasPrefix:@"file://"]) {
        return bh_mac_local_file_url_path(value);
    }
    return [value containsString:@"://"] ? nil : value.stringByExpandingTildeInPath;
}

CVPixelBufferRef bh_mac_new_bgra_buffer(size_t width, size_t height) {
    NSDictionary *attributes = @{
        (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (__bridge NSString *)kCVPixelBufferMetalCompatibilityKey: @YES
    };
    CVPixelBufferRef buffer = NULL;
    CVReturn status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                          (__bridge CFDictionaryRef)attributes, &buffer);
    return status == kCVReturnSuccess ? buffer : NULL;
}
