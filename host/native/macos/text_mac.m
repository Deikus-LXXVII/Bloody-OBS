#import <CoreText/CoreText.h>
#import <ImageIO/ImageIO.h>
#include <compression.h>
#include <errno.h>
#include <fcntl.h>
#include <os/lock.h>
#include <pthread.h>
#include <mach/mach.h>
#include <pthread/qos.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#import "mac_internal.h"

#define BH_MAC_STILL_MAX_EDGE 16384u
#define BH_MAC_STILL_FULL_THRESHOLD 512u
#define BH_MAC_STILL_MIN_DECODED_EDGE 16u
#define BH_MAC_STILL_MAX_DIVISOR 1024u
#define BH_MAC_STILL_MAX_FILE_BYTES (256ull * 1024ull * 1024ull)
#define BH_MAC_STILL_SHRINK_HYSTERESIS 0.85
#define BH_MAC_ANIMATION_MAX_FRAMES 256u
#define BH_MAC_ANIMATION_MAX_BYTES 536870912ull
#define BH_MAC_ANIMATION_WINDOW_FRAMES 4u
#define BH_MAC_ANIMATION_STREAMING_OVERHEAD_FRAMES 8u
#define BH_MAC_ANIMATION_MIN_DELAY_NS 20000000ull
#define BH_MAC_ANIMATION_DEFAULT_DELAY_NS 100000000ull
#define BH_MAC_ANIMATION_MAX_DELAY_NS 655350000000ull
#define BH_MAC_TEXT_MAX_FILE_BYTES 1048576
#define BH_MAC_TEXT_CHAT_TAIL_BYTES 65536
#define BH_MAC_TEXT_DEFAULT_SIZE 48.0
#define BH_MAC_TEXT_MAX_SIZE 1024.0
#define BH_MAC_TEXT_MAX_OUTLINE 64.0
#define BH_MAC_TEXT_POLL_NS 200000000ull
#define BH_MAC_OPAQUE_ALPHA_BITS 0xff000000u

static CGContextRef bh_mac_still_context(CVPixelBufferRef buffer) CF_RETURNS_RETAINED {
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef context = CGBitmapContextCreate(
        CVPixelBufferGetBaseAddress(buffer), CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer), 8,
        CVPixelBufferGetBytesPerRow(buffer), space,
        (CGBitmapInfo)kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
    CGColorSpaceRelease(space);
    return context;
}

static bool bh_mac_draw_into(CVPixelBufferRef buffer, void (^draw)(CGContextRef context)) {
    CVPixelBufferLockBaseAddress(buffer, 0);
    CGContextRef context = bh_mac_still_context(buffer);
    if (context != NULL) {
        CGContextClearRect(context, CGRectMake(0, 0, (CGFloat)CVPixelBufferGetWidth(buffer),
                                                (CGFloat)CVPixelBufferGetHeight(buffer)));
        draw(context);
        CGContextRelease(context);
    }
    CVPixelBufferUnlockBaseAddress(buffer, 0);
    return context != NULL;
}

static CVPixelBufferRef bh_mac_new_drawing(size_t width, size_t height, void (^draw)(CGContextRef context)) CF_RETURNS_RETAINED {
    CVPixelBufferRef buffer = bh_mac_new_bgra_buffer(width, height);
    if (buffer == NULL) {
        bh_common_set_error("cannot allocate the source surface");
        return NULL;
    }
    if (!bh_mac_draw_into(buffer, draw)) {
        CVPixelBufferRelease(buffer);
        return NULL;
    }
    return buffer;
}

static bool bh_mac_publish_drawing(BhMacSource *source, size_t width, size_t height, void (^draw)(CGContextRef context)) {
    CVPixelBufferRef buffer = bh_mac_new_drawing(width, height, draw);
    if (buffer == NULL) {
        return false;
    }
    [source publishPixelBuffer:buffer ptsNs:bh_now_ns() flags:BH_MAC_FRAME_PREMULTIPLIED];
    CVPixelBufferRelease(buffer);
    return true;
}

static int bh_mac_hex_digit(unichar character) {
    if (character >= '0' && character <= '9') {
        return character - '0';
    }
    if (character >= 'a' && character <= 'f') {
        return character - 'a' + 10;
    }
    return character >= 'A' && character <= 'F' ? character - 'A' + 10 : -1;
}

static bool bh_mac_parse_rgba(NSString *digits, uint32_t *rgba) {
    if (digits.length != 6u && digits.length != 8u) {
        return false;
    }
    uint32_t parsed = 0u;
    for (NSUInteger index = 0; index < digits.length; ++index) {
        int digit = bh_mac_hex_digit([digits characterAtIndex:index]);
        if (digit < 0) {
            return false;
        }
        parsed = (parsed << 4) | (uint32_t)digit;
    }
    *rgba = digits.length == 6u ? (parsed << 8) | 0xffu : parsed;
    return true;
}

static CGColorRef bh_mac_color(NSString *value, uint32_t fallback) CF_RETURNS_RETAINED {
    uint32_t rgba = fallback;
    NSString *digits = [value hasPrefix:@"#"] ? [value substringFromIndex:1u] : value;
    bh_mac_parse_rgba(digits, &rgba);
    return CGColorCreateSRGB((CGFloat)((rgba >> 24) & 0xffu) / 255.0, (CGFloat)((rgba >> 16) & 0xffu) / 255.0,
                             (CGFloat)((rgba >> 8) & 0xffu) / 255.0, (CGFloat)(rgba & 0xffu) / 255.0);
}

typedef struct BhMacTextStyle {
    double size;
    double outline;
    bool shadow;
    CTTextAlignment alignment;
} BhMacTextStyle;

static BhMacTextStyle bh_mac_text_style(NSDictionary<NSString *, NSString *> *settings) {
    double size = bh_mac_setting_number(settings, @"size", BH_MAC_TEXT_DEFAULT_SIZE);
    double outline = bh_mac_setting_number(settings, @"outline_px", 0.0);
    NSString *align = settings[@"align"];
    CTTextAlignment alignment = kCTTextAlignmentLeft;
    if ([align isEqualToString:@"center"]) {
        alignment = kCTTextAlignmentCenter;
    } else if ([align isEqualToString:@"right"]) {
        alignment = kCTTextAlignmentRight;
    }
    return (BhMacTextStyle){
        .size = MIN(MAX(size, 1.0), BH_MAC_TEXT_MAX_SIZE),
        .outline = MIN(MAX(outline, 0.0), BH_MAC_TEXT_MAX_OUTLINE),
        .shadow = bh_mac_setting_flag(settings, @"shadow", false),
        .alignment = alignment
    };
}

static NSAttributedString *bh_mac_attributed(NSString *text, CTFontRef font, CGColorRef color, BhMacTextStyle style, double stroke) {
    CTParagraphStyleSetting setting = {kCTParagraphStyleSpecifierAlignment, sizeof(style.alignment), &style.alignment};
    CTParagraphStyleRef paragraph = CTParagraphStyleCreate(&setting, 1u);
    NSMutableDictionary *attributes = [NSMutableDictionary dictionary];
    attributes[(__bridge NSString *)kCTFontAttributeName] = (__bridge id)font;
    attributes[(__bridge NSString *)kCTForegroundColorAttributeName] = (__bridge id)color;
    attributes[(__bridge NSString *)kCTParagraphStyleAttributeName] = (__bridge_transfer id)paragraph;
    if (stroke > 0.0) {
        attributes[(__bridge NSString *)kCTStrokeWidthAttributeName] = @(stroke);
        attributes[(__bridge NSString *)kCTStrokeColorAttributeName] = (__bridge id)color;
    }
    return [[NSAttributedString alloc] initWithString:text attributes:attributes];
}

static void bh_mac_draw_frame(CGContextRef context, NSAttributedString *text, CGRect box) {
    CTFramesetterRef setter = CTFramesetterCreateWithAttributedString((__bridge CFAttributedStringRef)text);
    CGPathRef path = CGPathCreateWithRect(box, NULL);
    CTFrameRef frame = CTFramesetterCreateFrame(setter, CFRangeMake(0, 0), path, NULL);
    CTFrameDraw(frame, context);
    CFRelease(frame);
    CGPathRelease(path);
    CFRelease(setter);
}

static CGSize bh_mac_measure(NSAttributedString *text, CGFloat widthLimit) {
    CTFramesetterRef setter = CTFramesetterCreateWithAttributedString((__bridge CFAttributedStringRef)text);
    CGSize fit = CTFramesetterSuggestFrameSizeWithConstraints(setter, CFRangeMake(0, 0), NULL,
                                                              CGSizeMake(widthLimit, CGFLOAT_MAX), NULL);
    CFRelease(setter);
    return fit;
}

static bool bh_mac_render_text(
    BhMacSource *source,
    NSString *text,
    NSDictionary<NSString *, NSString *> *settings,
    CGSize fixed
) {
    BhMacTextStyle style = bh_mac_text_style(settings);
    NSString *name = settings[@"font"].length > 0u ? settings[@"font"] : @"Helvetica";
    CTFontRef font = CTFontCreateWithName((__bridge CFStringRef)name, style.size, NULL);
    CGColorRef fill = bh_mac_color(settings[@"color"], 0xffffffffu);
    CGColorRef edge = bh_mac_color(settings[@"outline_color"], 0x000000ffu);
    CGColorRef shade = bh_mac_color(nil, 0x000000b0u);
    double offset = style.shadow ? ceil(style.size * 0.08) : 0.0;
    double blur = style.shadow ? ceil(style.size * 0.08) : 0.0;
    CGFloat padding = (CGFloat)(ceil(style.outline) + offset + blur + 2.0);
    NSAttributedString *body = bh_mac_attributed(text, font, fill, style, 0.0);
    CGFloat limit = fixed.width > 0 ? MAX(fixed.width - 2 * padding, 1) : CGFLOAT_MAX;
    CGSize fit = text.length > 0u ? bh_mac_measure(body, limit) : CGSizeZero;
    CGFloat width = fixed.width > 0 ? fixed.width : ceil(fit.width) + 1 + 2 * padding;
    CGFloat height = fixed.height > 0 ? fixed.height : ceil(fit.height) + 2 * padding;
    size_t pixelWidth = (size_t)MIN(MAX(width, 2), BH_MAC_STILL_MAX_EDGE);
    size_t pixelHeight = (size_t)MIN(MAX(height, 2), BH_MAC_STILL_MAX_EDGE);
    CGRect box = CGRectMake(padding, padding, MAX((CGFloat)pixelWidth - 2 * padding, 1),
                            MAX((CGFloat)pixelHeight - 2 * padding, 1));
    NSAttributedString *rim = style.outline > 0.0
        ? bh_mac_attributed(text, font, edge, style, style.outline * 200.0 / style.size)
        : nil;
    bool published = bh_mac_publish_drawing(source, pixelWidth, pixelHeight, ^(CGContextRef context) {
        if (text.length == 0u) {
            return;
        }
        CGContextSetShouldSmoothFonts(context, false);
        CGContextSetLineJoin(context, kCGLineJoinRound);
        if (style.shadow) {
            CGContextSetShadowWithColor(context, CGSizeMake((CGFloat)offset, (CGFloat)-offset), (CGFloat)blur, shade);
            CGContextBeginTransparencyLayer(context, NULL);
        }
        if (rim != nil) {
            bh_mac_draw_frame(context, rim, box);
        }
        bh_mac_draw_frame(context, body, box);
        if (style.shadow) {
            CGContextEndTransparencyLayer(context);
        }
    });
    CGColorRelease(shade);
    CGColorRelease(edge);
    CGColorRelease(fill);
    CFRelease(font);
    return published;
}

static bool bh_mac_is_utf8_continuation(uint8_t byte) {
    return (byte & 0xc0u) == 0x80u;
}

static NSUInteger bh_mac_complete_utf8_length(const uint8_t *bytes, NSUInteger length) {
    NSUInteger lead = length;
    while (lead > 0u && length - lead < 3u && bh_mac_is_utf8_continuation(bytes[lead - 1u])) {
        --lead;
    }
    if (lead == 0u) {
        return length;
    }
    uint8_t first = bytes[lead - 1u];
    NSUInteger expected = first >= 0xf0u ? 4u : first >= 0xe0u ? 3u : first >= 0xc0u ? 2u : 1u;
    return length - (lead - 1u) < expected ? lead - 1u : length;
}

static NSData *bh_mac_read_at(int descriptor, off_t offset, NSUInteger wanted) {
    NSMutableData *data = [NSMutableData dataWithLength:wanted];
    NSUInteger filled = 0u;
    while (filled < wanted) {
        ssize_t count = pread(descriptor, (uint8_t *)data.mutableBytes + filled, wanted - filled, offset + (off_t)filled);
        if (count < 0 && errno == EINTR) {
            continue;
        }
        if (count <= 0) {
            break;
        }
        filled += (NSUInteger)count;
    }
    data.length = filled;
    return data;
}

static NSData *bh_mac_drop_partial_first_line(NSData *data) {
    const uint8_t *bytes = data.bytes;
    const uint8_t *newline = memchr(bytes, '\n', data.length);
    NSUInteger skip = newline != NULL ? (NSUInteger)(newline - bytes) + 1u : 0u;
    while (skip < data.length && bh_mac_is_utf8_continuation(bytes[skip])) {
        ++skip;
    }
    return [data subdataWithRange:NSMakeRange(skip, data.length - skip)];
}

static NSString *bh_mac_read_text_file(NSString *path, bool tailOnly) {
    int descriptor = open(path.fileSystemRepresentation, O_RDONLY | O_NONBLOCK);
    if (descriptor < 0) {
        return @"";
    }
    struct stat info = {0};
    if (fstat(descriptor, &info) != 0 || !S_ISREG(info.st_mode)) {
        close(descriptor);
        return @"";
    }
    off_t limit = tailOnly ? BH_MAC_TEXT_CHAT_TAIL_BYTES : BH_MAC_TEXT_MAX_FILE_BYTES;
    bool clipped = info.st_size > limit;
    off_t start = tailOnly && clipped ? info.st_size - limit : 0;
    NSData *data = bh_mac_read_at(descriptor, start, (NSUInteger)(clipped ? limit : info.st_size));
    close(descriptor);
    if (clipped && tailOnly) {
        data = bh_mac_drop_partial_first_line(data);
    } else if (clipped) {
        data = [data subdataWithRange:NSMakeRange(0u, bh_mac_complete_utf8_length(data.bytes, data.length))];
    }
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}

static NSString *bh_mac_last_lines(NSString *text, NSUInteger count) {
    NSMutableArray<NSString *> *lines = [[text componentsSeparatedByString:@"\n"] mutableCopy];
    while (lines.count > 0u && lines.lastObject.length == 0u) {
        [lines removeLastObject];
    }
    if (lines.count > count) {
        [lines removeObjectsInRange:NSMakeRange(0u, lines.count - count)];
    }
    return [lines componentsJoinedByString:@"\n"];
}

@interface BhMacTextSource : NSObject {
@public
    __weak BhMacSource *source;
    dispatch_queue_t queue;
    dispatch_source_t watcher;
    NSMutableDictionary<NSString *, NSString *> *settings;
    CGSize fixed;
    NSString *shown;
    struct stat stamp;
    BOOL active;
    BOOL closed;
}
@end

@implementation BhMacTextSource
- (BOOL)fileChanged {
    NSString *path = bh_mac_setting_path(settings, @"file");
    if (path == nil) {
        return NO;
    }
    struct stat current = {0};
    if (stat(path.fileSystemRepresentation, &current) != 0) {
        memset(&current, 0, sizeof(current));
    }
    BOOL changed = current.st_ino != stamp.st_ino || current.st_size != stamp.st_size
        || current.st_mtimespec.tv_sec != stamp.st_mtimespec.tv_sec
        || current.st_mtimespec.tv_nsec != stamp.st_mtimespec.tv_nsec;
    stamp = current;
    return changed;
}

- (NSString *)currentText {
    NSString *path = bh_mac_setting_path(settings, @"file");
    double lines = bh_mac_setting_number(settings, @"chat_log", 0.0);
    NSUInteger tail = (NSUInteger)MIN(MAX(lines, 0.0), 1000.0);
    NSString *text = path != nil ? bh_mac_read_text_file(path, tail > 0u) : (settings[@"text"] ?: @"");
    if (text == nil) {
        return nil;
    }
    text = [text stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"];
    return tail > 0u ? bh_mac_last_lines(text, tail) : text;
}

- (BOOL)render {
    NSString *text = [self currentText] ?: shown ?: @"";
    shown = text;
    BhMacSource *target = source;
    return target != nil && bh_mac_render_text(target, text, settings, fixed);
}

- (void)poll {
    if (closed || !active || ![self fileChanged]) {
        return;
    }
    NSString *text = [self currentText];
    if (text == nil) {
        memset(&stamp, 0, sizeof(stamp));
        return;
    }
    if (![text isEqualToString:shown]) {
        [self render];
    }
}

- (void)followFile {
    BOOL wanted = !closed && bh_mac_setting_path(settings, @"file") != nil;
    if (wanted == (watcher != nil)) {
        return;
    }
    if (!wanted) {
        dispatch_source_cancel(watcher);
        watcher = nil;
        return;
    }
    watcher = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
    dispatch_source_set_timer(watcher, dispatch_time(DISPATCH_TIME_NOW, BH_MAC_TEXT_POLL_NS), BH_MAC_TEXT_POLL_NS,
                              BH_MAC_TEXT_POLL_NS / 4u);
    __weak BhMacTextSource *follower = self;
    dispatch_source_set_event_handler(watcher, ^{
        @autoreleasepool {
            [follower poll];
        }
    });
    dispatch_resume(watcher);
}

- (BOOL)apply:(NSDictionary<NSString *, NSString *> *)update {
    __block BOOL applied = NO;
    dispatch_sync(queue, ^{
        if (self->closed) {
            return;
        }
        if (update[@"text"] != nil && update[@"file"] == nil) {
            [self->settings removeObjectForKey:@"file"];
        }
        [self->settings addEntriesFromDictionary:update];
        memset(&self->stamp, 0, sizeof(self->stamp));
        [self fileChanged];
        [self followFile];
        applied = [self render];
    });
    return applied;
}

- (void)setActive:(BOOL)value {
    dispatch_sync(queue, ^{
        self->active = value;
        @autoreleasepool {
            [self poll];
        }
    });
}

- (void)close {
    dispatch_sync(queue, ^{
        if (self->closed) {
            return;
        }
        self->closed = YES;
        [self followFile];
    });
}
@end

bool bh_mac_text_attach(BhMacSource *source, const BhSourceDesc *desc, NSDictionary<NSString *, NSString *> *settings) {
    BhMacTextSource *text = [[BhMacTextSource alloc] init];
    text->source = source;
    text->queue = dispatch_queue_create("bloody.text", DISPATCH_QUEUE_SERIAL);
    text->settings = [NSMutableDictionary dictionary];
    text->fixed = CGSizeMake((CGFloat)MIN(desc->w, BH_MAC_STILL_MAX_EDGE), (CGFloat)MIN(desc->h, BH_MAC_STILL_MAX_EDGE));
    text->active = YES;
    if (![text apply:settings]) {
        [text close];
        return false;
    }
    return bh_mac_source_install(source, ^(BOOL active) {
        [text setActive:active];
    }, ^{
        [text close];
    }, ^BOOL(NSDictionary<NSString *, NSString *> *update) {
        return [text apply:update];
    });
}

static _Atomic uint64_t g_live_image_frames;
static _Atomic uint64_t g_decoded_image_frames;
static _Atomic uint64_t g_kept_image_bytes;
static _Atomic uint64_t g_refused_image_frame = UINT64_MAX;
static _Atomic bool g_image_decoding_held;
static _Atomic uint32_t g_fail_next_still_resize;
static _Atomic uint64_t g_promoted_image_opens;
static _Atomic bool g_preload_blocked;
static dispatch_semaphore_t g_preload_gate;
static os_unfair_lock g_preload_gate_lock = OS_UNFAIR_LOCK_INIT;
static _Atomic bool g_preload_decode_pause;
static _Atomic int32_t g_last_preload_priority;
static dispatch_semaphore_t g_preload_decode_entered;
static dispatch_semaphore_t g_preload_decode_release;
static os_unfair_lock g_preload_decode_lock = OS_UNFAIR_LOCK_INIT;
static dispatch_queue_t bh_mac_image_preload_queue(void);

uint64_t bh_mac_image_live_frames(void) {
    return atomic_load_explicit(&g_live_image_frames, memory_order_relaxed);
}

uint64_t bh_mac_image_decoded_frames(void) {
    return atomic_load_explicit(&g_decoded_image_frames, memory_order_relaxed);
}

uint64_t bh_mac_image_kept_bytes(void) {
    return atomic_load_explicit(&g_kept_image_bytes, memory_order_relaxed);
}

void bh_mac_image_refuse_frame(uint64_t index) {
    atomic_store_explicit(&g_refused_image_frame, index, memory_order_relaxed);
}

void bh_mac_image_hold_decoding(uint32_t held) {
    atomic_store_explicit(&g_image_decoding_held, held != 0u, memory_order_relaxed);
}

void bh_mac_image_fail_next_resize(uint32_t armed) {
    atomic_store_explicit(&g_fail_next_still_resize, armed != 0u ? 1u : 0u, memory_order_relaxed);
}

uint64_t bh_mac_image_promoted_opens(void) {
    return atomic_load_explicit(&g_promoted_image_opens, memory_order_relaxed);
}

void bh_mac_image_block_preload(uint32_t blocked) {
    if (blocked != 0u) {
        if (atomic_exchange_explicit(&g_preload_blocked, true, memory_order_acq_rel)) {
            return;
        }
        dispatch_semaphore_t gate = dispatch_semaphore_create(0);
        dispatch_semaphore_t entered = dispatch_semaphore_create(0);
        os_unfair_lock_lock(&g_preload_gate_lock);
        g_preload_gate = gate;
        os_unfair_lock_unlock(&g_preload_gate_lock);
        dispatch_async(bh_mac_image_preload_queue(), ^{
            dispatch_semaphore_signal(entered);
            dispatch_semaphore_wait(gate, DISPATCH_TIME_FOREVER);
        });
        dispatch_semaphore_wait(entered, DISPATCH_TIME_FOREVER);
        return;
    }
    if (!atomic_exchange_explicit(&g_preload_blocked, false, memory_order_acq_rel)) {
        return;
    }
    os_unfair_lock_lock(&g_preload_gate_lock);
    dispatch_semaphore_t gate = g_preload_gate;
    g_preload_gate = nil;
    os_unfair_lock_unlock(&g_preload_gate_lock);
    if (gate != nil) {
        dispatch_semaphore_signal(gate);
    }
}

void bh_mac_image_arm_decode_pause(uint32_t armed) {
    if (armed != 0u) {
        atomic_store_explicit(&g_last_preload_priority, 0, memory_order_release);
        dispatch_semaphore_t entered = dispatch_semaphore_create(0);
        dispatch_semaphore_t release = dispatch_semaphore_create(0);
        os_unfair_lock_lock(&g_preload_decode_lock);
        g_preload_decode_entered = entered;
        g_preload_decode_release = release;
        os_unfair_lock_unlock(&g_preload_decode_lock);
        atomic_store_explicit(&g_preload_decode_pause, true, memory_order_release);
        return;
    }
    atomic_store_explicit(&g_preload_decode_pause, false, memory_order_release);
    os_unfair_lock_lock(&g_preload_decode_lock);
    dispatch_semaphore_t release = g_preload_decode_release;
    g_preload_decode_entered = nil;
    g_preload_decode_release = nil;
    os_unfair_lock_unlock(&g_preload_decode_lock);
    if (release != nil) {
        dispatch_semaphore_signal(release);
    }
}

void bh_mac_image_wait_decode_entered(void) {
    os_unfair_lock_lock(&g_preload_decode_lock);
    dispatch_semaphore_t entered = g_preload_decode_entered;
    os_unfair_lock_unlock(&g_preload_decode_lock);
    if (entered != nil) {
        dispatch_semaphore_wait(entered, DISPATCH_TIME_FOREVER);
    }
}

int32_t bh_mac_image_last_preload_priority(void) {
    return atomic_load_explicit(&g_last_preload_priority, memory_order_acquire);
}

@interface BhMacImageFrame : NSObject {
@public
    CVPixelBufferRef buffer;
    uint32_t flags;
    uint64_t number;
}
@end

@implementation BhMacImageFrame
- (instancetype)initWithBuffer:(CVPixelBufferRef)decoded flags:(uint32_t)described number:(uint64_t)position {
    self = [super init];
    buffer = decoded;
    flags = described;
    number = position;
    atomic_fetch_add_explicit(&g_live_image_frames, 1u, memory_order_relaxed);
    return self;
}

- (void)dealloc {
    CVPixelBufferRelease(buffer);
    atomic_fetch_sub_explicit(&g_live_image_frames, 1u, memory_order_relaxed);
}
@end

static uint64_t bh_mac_animation_delay_ns(CGImageSourceRef file, size_t index) {
    NSDictionary *properties = (__bridge_transfer NSDictionary *)CGImageSourceCopyPropertiesAtIndex(file, index, NULL);
    NSDictionary *gif = properties[(__bridge NSString *)kCGImagePropertyGIFDictionary];
    NSNumber *delay = gif[(__bridge NSString *)kCGImagePropertyGIFUnclampedDelayTime]
        ?: gif[(__bridge NSString *)kCGImagePropertyGIFDelayTime];
    double nanoseconds = round(delay.doubleValue * 1000.0) * 1e6;
    bool usable = isfinite(nanoseconds) && nanoseconds >= (double)BH_MAC_ANIMATION_MIN_DELAY_NS
        && nanoseconds <= (double)BH_MAC_ANIMATION_MAX_DELAY_NS;
    return usable ? (uint64_t)nanoseconds : BH_MAC_ANIMATION_DEFAULT_DELAY_NS;
}

static uint64_t bh_mac_animation_frame_bytes(CGImageSourceRef file, NSUInteger width, NSUInteger height) {
    NSDictionary *container = (__bridge_transfer NSDictionary *)CGImageSourceCopyProperties(file, NULL);
    NSDictionary *gif = container[(__bridge NSString *)kCGImagePropertyGIFDictionary];
    uint64_t canvasWidth = [gif[(__bridge NSString *)kCGImagePropertyGIFCanvasPixelWidth] unsignedShortValue];
    uint64_t canvasHeight = [gif[(__bridge NSString *)kCGImagePropertyGIFCanvasPixelHeight] unsignedShortValue];
    return MAX(canvasWidth, (uint64_t)width) * MAX(canvasHeight, (uint64_t)height) * 4u;
}

static bool bh_mac_animation_streams(uint64_t frames, uint64_t frameBytes, uint64_t fileBytes) {
    return frames / 2u * frameBytes >= BH_MAC_ANIMATION_STREAMING_OVERHEAD_FRAMES * frameBytes + fileBytes;
}

static bool bh_mac_same_file(const struct stat *first, const struct stat *second) {
    return first->st_dev == second->st_dev && first->st_ino == second->st_ino && first->st_size == second->st_size
        && memcmp(&first->st_mtimespec, &second->st_mtimespec, sizeof(first->st_mtimespec)) == 0
        && memcmp(&first->st_ctimespec, &second->st_ctimespec, sizeof(first->st_ctimespec)) == 0;
}

static size_t bh_mac_animation_frames(CGImageSourceRef file, NSUInteger width, NSUInteger height) {
    CFStringRef type = CGImageSourceGetType(file);
    if (type == NULL || !CFEqual(type, CFSTR("com.compuserve.gif"))) {
        return 1u;
    }
    size_t affordable = (size_t)(BH_MAC_ANIMATION_MAX_BYTES / bh_mac_animation_frame_bytes(file, width, height));
    return MIN(MIN(CGImageSourceGetCount(file), affordable), (size_t)BH_MAC_ANIMATION_MAX_FRAMES);
}

typedef struct BhMacImageSizing {
    bool hasScale;
    bool hasFit;
    bool holdShrink;
    double scale;
    uint32_t fitMode;
    double fitBw;
    double fitBh;
    double fitSx;
    double fitSy;
    double fitGain;
    double fitKw;
    double fitKh;
} BhMacImageSizing;

static bool bh_mac_orientation_swaps_axes(NSUInteger orientation) {
    return orientation >= 5u && orientation <= 8u;
}

static bool bh_mac_image_may_have_alpha(CGImageSourceRef file, NSDictionary *properties) {
    NSNumber *hasAlpha = properties[(__bridge NSString *)kCGImagePropertyHasAlpha];
    if (hasAlpha != nil) {
        return hasAlpha.boolValue;
    }
    CFStringRef type = CGImageSourceGetType(file);
    return type == NULL || !CFEqual(type, CFSTR("public.jpeg"));
}

static bool bh_mac_parse_strict_double(NSDictionary<NSString *, NSString *> *settings, NSString *key, double *out) {
    NSString *value = settings[key];
    if (value == nil) {
        return false;
    }
    NSScanner *scanner = [NSScanner scannerWithString:value];
    double number = 0.0;
    if (![scanner scanDouble:&number] || !scanner.atEnd || !isfinite(number)) {
        return false;
    }
    *out = number;
    return true;
}

static bool bh_mac_has_sizing_keys(NSDictionary<NSString *, NSString *> *settings) {
    return settings[@"decode_scale"] != nil || settings[@"fit_mode"] != nil || settings[@"hold_shrink"] != nil;
}

static bool bh_mac_parse_image_sizing(NSDictionary<NSString *, NSString *> *settings, BhMacImageSizing *out) {
    memset(out, 0, sizeof(*out));
    out->holdShrink = bh_mac_setting_flag(settings, @"hold_shrink", false);
    if (settings[@"decode_scale"] != nil) {
        double scale = 0.0;
        if (!bh_mac_parse_strict_double(settings, @"decode_scale", &scale) || scale < 0.0 || scale > 1024.0) {
            bh_common_set_error("image decode_scale must be a finite number between 0 and 1024");
            return false;
        }
        if (scale > 0.0) {
            out->hasScale = true;
            out->scale = scale;
        }
    }
    if (settings[@"fit_mode"] != nil) {
        double mode = 0.0;
        if (!bh_mac_parse_strict_double(settings, @"fit_mode", &mode) || mode < 0.0 || mode > 6.0 || floor(mode) != mode) {
            bh_common_set_error("image fit_mode must be an integer between 0 and 6");
            return false;
        }
        if (mode > 0.0) {
            if (!bh_mac_parse_strict_double(settings, @"fit_bw", &out->fitBw)
                || !bh_mac_parse_strict_double(settings, @"fit_bh", &out->fitBh)
                || !bh_mac_parse_strict_double(settings, @"fit_sx", &out->fitSx)
                || !bh_mac_parse_strict_double(settings, @"fit_sy", &out->fitSy)
                || !bh_mac_parse_strict_double(settings, @"fit_gain", &out->fitGain)
                || !bh_mac_parse_strict_double(settings, @"fit_kw", &out->fitKw)
                || !bh_mac_parse_strict_double(settings, @"fit_kh", &out->fitKh)
                || out->fitBw <= 0.0 || out->fitBh <= 0.0 || out->fitSx <= 0.0 || out->fitSy <= 0.0
                || out->fitGain <= 0.0 || out->fitKw <= 0.0 || out->fitKh <= 0.0) {
                bh_common_set_error("image fit bounds require positive finite values");
                return false;
            }
            out->hasFit = true;
            out->fitMode = (uint32_t)mode;
        }
    }
    return true;
}

static double bh_mac_fit_rate(uint32_t originalWidth, uint32_t originalHeight, const BhMacImageSizing *sizing) {
    double cropW = (double)originalWidth * sizing->fitKw;
    double cropH = (double)originalHeight * sizing->fitKh;
    if (!(cropW > 0.0 && cropH > 0.0)) {
        return 1.0;
    }
    if (sizing->fitMode == 1u) {
        return MAX(sizing->fitBw / cropW, sizing->fitBh / cropH) * sizing->fitGain;
    }
    double width = cropW * sizing->fitSx;
    double height = cropH * sizing->fitSy;
    bool boundsNarrower = (sizing->fitBw / sizing->fitBh) < (width / height);
    double toWidth = sizing->fitBw / width;
    double toHeight = sizing->fitBh / height;
    double factor = 1.0;
    switch (sizing->fitMode) {
        case 2u:
            factor = boundsNarrower ? toWidth : toHeight;
            break;
        case 3u:
            factor = boundsNarrower ? toHeight : toWidth;
            break;
        case 4u:
            factor = toWidth;
            break;
        case 5u:
            factor = toHeight;
            break;
        case 6u:
            factor = (width > sizing->fitBw || height > sizing->fitBh) ? (boundsNarrower ? toWidth : toHeight) : 1.0;
            break;
        default:
            factor = 1.0;
            break;
    }
    return MAX(sizing->fitSx, sizing->fitSy) * factor * sizing->fitGain;
}

static double bh_mac_effective_rate(uint32_t originalWidth, uint32_t originalHeight, const BhMacImageSizing *sizing) {
    if (sizing == NULL || (!sizing->hasScale && !sizing->hasFit)) {
        return 1.0;
    }
    double rate = sizing->hasScale ? sizing->scale : 0.0;
    if (sizing->hasFit) {
        rate = MAX(rate, bh_mac_fit_rate(originalWidth, originalHeight, sizing));
    }
    return rate > 0.0 && isfinite(rate) ? rate : 1.0;
}

static NSUInteger bh_mac_decode_divisor(NSUInteger longest, double rate) {
    if (longest <= BH_MAC_STILL_FULL_THRESHOLD || !(rate > 0.0) || !isfinite(rate) || rate > 0.5) {
        return 1u;
    }
    NSUInteger divisor = 1u;
    while (divisor < BH_MAC_STILL_MAX_DIVISOR && (1.0 / (double)(divisor * 2u)) >= rate
           && (longest + divisor * 2u - 1u) / (divisor * 2u) >= BH_MAC_STILL_MIN_DECODED_EDGE) {
        divisor *= 2u;
    }
    return divisor;
}

static NSUInteger bh_mac_hysteresis_divisor(
    NSUInteger currentDivisor,
    NSUInteger neededDivisor,
    NSUInteger longest,
    double rate,
    bool holdShrink
) {
    if (longest <= BH_MAC_STILL_FULL_THRESHOLD) {
        return 1u;
    }
    if (currentDivisor == 0u || neededDivisor < currentDivisor) {
        return neededDivisor;
    }
    if (neededDivisor == currentDivisor || holdShrink) {
        return currentDivisor;
    }
    NSUInteger candidate = currentDivisor;
    while (candidate < neededDivisor) {
        NSUInteger next = candidate * 2u;
        if (rate <= BH_MAC_STILL_SHRINK_HYSTERESIS / (double)next) {
            candidate = next;
        } else {
            break;
        }
    }
    return candidate;
}

static dispatch_queue_t bh_mac_still_decode_queue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_queue_attr_t background =
            dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
        queue = dispatch_queue_create("bloody.image.still", background);
    });
    return queue;
}

static dispatch_queue_t bh_mac_image_preload_queue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_queue_attr_t background =
            dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
        queue = dispatch_queue_create("bloody.image.preload", background);
    });
    return queue;
}

static CGImageRef bh_mac_decode_frame(CGImageSourceRef file, size_t index, NSUInteger orientation, NSUInteger longest)
    CF_RETURNS_RETAINED {
    if (orientation <= 1u) {
        return CGImageSourceCreateImageAtIndex(file, index, NULL);
    }
    NSDictionary *upright = @{
        (__bridge NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
        (__bridge NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
        (__bridge NSString *)kCGImageSourceThumbnailMaxPixelSize: @(longest)
    };
    return CGImageSourceCreateThumbnailAtIndex(file, index, (__bridge CFDictionaryRef)upright);
}

static bool bh_mac_every_pixel_is_opaque(CVPixelBufferRef bgra) {
    if (CVPixelBufferLockBaseAddress(bgra, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) {
        return false;
    }
    const uint8_t *bytes = CVPixelBufferGetBaseAddress(bgra);
    size_t stride = CVPixelBufferGetBytesPerRow(bgra);
    size_t width = CVPixelBufferGetWidth(bgra);
    size_t height = CVPixelBufferGetHeight(bgra);
    uint32_t common = UINT32_MAX;
    for (size_t row = 0; row < height && common >= BH_MAC_OPAQUE_ALPHA_BITS; ++row) {
        const uint32_t *pixels = (const uint32_t *)(const void *)(bytes + row * stride);
        for (size_t column = 0; column < width; ++column) {
            common &= pixels[column];
        }
    }
    CVPixelBufferUnlockBaseAddress(bgra, kCVPixelBufferLock_ReadOnly);
    return common >= BH_MAC_OPAQUE_ALPHA_BITS;
}

static CVPixelBufferRef bh_mac_new_image_buffer(CGImageRef image, CVPixelBufferPoolRef pool) CF_RETURNS_RETAINED {
    size_t width = CGImageGetWidth(image);
    size_t height = CGImageGetHeight(image);
    void (^copy)(CGContextRef) = ^(CGContextRef context) {
        CGContextSetBlendMode(context, kCGBlendModeCopy);
        CGContextSetInterpolationQuality(context, kCGInterpolationNone);
        CGContextDrawImage(context, CGRectMake(0, 0, (CGFloat)width, (CGFloat)height), image);
    };
    if (pool == NULL) {
        return bh_mac_new_drawing(width, height, copy);
    }
    CVPixelBufferRef buffer = NULL;
    if (CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer) != kCVReturnSuccess) {
        return NULL;
    }
    if (!bh_mac_draw_into(buffer, copy)) {
        CVPixelBufferRelease(buffer);
        return NULL;
    }
    return buffer;
}

static CVPixelBufferRef bh_mac_decode_still_buffer(
    CGImageSourceRef file,
    NSUInteger orientation,
    NSUInteger longest,
    uint32_t originalWidth,
    uint32_t originalHeight,
    double rate,
    NSUInteger divisor,
    bool mayHaveAlpha,
    NSUInteger *usedDivisor,
    uint32_t *flagsOut
) CF_RETURNS_RETAINED {
    while (divisor > 1u) {
        NSUInteger targetLongest = (longest + divisor - 1u) / divisor;
        NSDictionary *options = @{
            (__bridge NSString *)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
            (__bridge NSString *)kCGImageSourceCreateThumbnailWithTransform: @YES,
            (__bridge NSString *)kCGImageSourceThumbnailMaxPixelSize: @(targetLongest)
        };
        CGImageRef image = CGImageSourceCreateThumbnailAtIndex(file, 0u, (__bridge CFDictionaryRef)options);
        if (image == NULL) {
            return NULL;
        }
        size_t decodedW = CGImageGetWidth(image);
        size_t decodedH = CGImageGetHeight(image);
        double neededW = ceil((double)originalWidth * rate - 1e-5);
        double neededH = ceil((double)originalHeight * rate - 1e-5);
        if ((double)decodedW < neededW || (double)decodedH < neededH) {
            CGImageRelease(image);
            divisor /= 2u;
            continue;
        }
        CVPixelBufferRef buffer = bh_mac_new_image_buffer(image, NULL);
        CGImageRelease(image);
        if (buffer != NULL && flagsOut != NULL) {
            bool opaque = !mayHaveAlpha && bh_mac_every_pixel_is_opaque(buffer);
            *flagsOut = BH_MAC_FRAME_PREMULTIPLIED | (opaque ? BH_MAC_FRAME_OPAQUE : 0u);
        }
        if (usedDivisor != NULL) {
            *usedDivisor = divisor;
        }
        return buffer;
    }
    CGImageRef image = bh_mac_decode_frame(file, 0u, orientation, longest);
    CVPixelBufferRef buffer = image != NULL ? bh_mac_new_image_buffer(image, NULL) : NULL;
    CGImageRelease(image);
    if (buffer != NULL && flagsOut != NULL) {
        *flagsOut = BH_MAC_FRAME_PREMULTIPLIED | (bh_mac_every_pixel_is_opaque(buffer) ? BH_MAC_FRAME_OPAQUE : 0u);
    }
    if (usedDivisor != NULL) {
        *usedDivisor = 1u;
    }
    return buffer;
}

static CVPixelBufferPoolRef bh_mac_new_frame_pool(size_t width, size_t height) CF_RETURNS_RETAINED {
    NSDictionary *attributes = @{
        (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
        (__bridge NSString *)kCVPixelBufferWidthKey: @(width),
        (__bridge NSString *)kCVPixelBufferHeightKey: @(height),
        (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (__bridge NSString *)kCVPixelBufferMetalCompatibilityKey: @YES
    };
    CVPixelBufferPoolRef pool = NULL;
    CVReturn status = CVPixelBufferPoolCreate(kCFAllocatorDefault, NULL, (__bridge CFDictionaryRef)attributes, &pool);
    return status == kCVReturnSuccess ? pool : NULL;
}

static size_t bh_mac_pixel_bytes(CVPixelBufferRef buffer) {
    return CVPixelBufferGetBytesPerRow(buffer) * CVPixelBufferGetHeight(buffer);
}

static NSData *bh_mac_pack_pixels(CVPixelBufferRef buffer, NSMutableData *room) {
    CVPixelBufferLockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
    size_t length = bh_mac_pixel_bytes(buffer);
    size_t packed = compression_encode_buffer(room.mutableBytes, room.length, CVPixelBufferGetBaseAddress(buffer), length,
                                              NULL, COMPRESSION_LZ4);
    CVPixelBufferUnlockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
    return packed > 0u ? [NSData dataWithBytes:room.bytes length:packed] : nil;
}

static CVPixelBufferRef bh_mac_new_unpacked_buffer(NSData *packed, CVPixelBufferPoolRef pool) CF_RETURNS_RETAINED {
    CVPixelBufferRef buffer = NULL;
    if (CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer) != kCVReturnSuccess) {
        return NULL;
    }
    CVPixelBufferLockBaseAddress(buffer, 0);
    size_t length = bh_mac_pixel_bytes(buffer);
    size_t unpacked = compression_decode_buffer(CVPixelBufferGetBaseAddress(buffer), length, packed.bytes, packed.length,
                                                NULL, COMPRESSION_LZ4);
    CVPixelBufferUnlockBaseAddress(buffer, 0);
    if (unpacked != length) {
        CVPixelBufferRelease(buffer);
        return NULL;
    }
    return buffer;
}

static NSData *bh_mac_read_file_bytes(NSString *path, const struct stat *expected) {
    int descriptor = open(path.fileSystemRepresentation, O_RDONLY | O_CLOEXEC | O_NONBLOCK);
    if (descriptor < 0) {
        return nil;
    }
    struct stat before = {0};
    if (fstat(descriptor, &before) != 0 || !S_ISREG(before.st_mode) || before.st_size <= 0
        || (uint64_t)before.st_size > BH_MAC_STILL_MAX_FILE_BYTES
        || (expected != NULL && !bh_mac_same_file(expected, &before))) {
        close(descriptor);
        return nil;
    }
    NSData *data = bh_mac_read_at(descriptor, 0, (NSUInteger)before.st_size);
    uint8_t extra = 0u;
    ssize_t tail = pread(descriptor, &extra, 1u, before.st_size);
    struct stat after = {0};
    bool intact = data.length == (NSUInteger)before.st_size && tail == 0 && fstat(descriptor, &after) == 0
        && bh_mac_same_file(&before, &after);
    close(descriptor);
    return intact ? data : nil;
}

@interface BhMacImage : NSObject {
    CGImageSourceRef file;
    CVPixelBufferPoolRef pool;
    dispatch_source_t refill;
    NSUInteger orientation;
    NSUInteger longest;
    os_unfair_lock lock;
    NSMutableArray<BhMacImageFrame *> *ready;
    NSMutableArray *cache;
    BOOL streaming;
    NSMutableData *packingRoom;
    uint64_t delays[BH_MAC_ANIMATION_MAX_FRAMES];
    uint32_t flags[BH_MAC_ANIMATION_MAX_FRAMES];
    uint64_t decoded;
    uint64_t wanted;
    BOOL cancelled;
    uint64_t heldFileBytes;
    uint64_t cacheBytes;
    uint64_t readyBytes;
    uint64_t packingRoomBytes;
    uint64_t stillBufferBytes;
@public
    NSUInteger count;
    uint64_t cycleNs;
    uint32_t originalWidth;
    uint32_t originalHeight;
    NSUInteger decodedDivisor;
    NSUInteger maxEdge;
    NSData *compressedBytes;
}
@end

@implementation BhMacImage
- (instancetype)initWithPath:(NSString *)path sizing:(const BhMacImageSizing *)sizing {
    self = [super init];
    lock = OS_UNFAIR_LOCK_INIT;
    ready = [NSMutableArray array];
    decodedDivisor = 1u;
    struct stat checked = {0};
    BOOL statted = stat(path.fileSystemRepresentation, &checked) == 0;
    file = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], NULL);
    if (file == NULL) {
        return nil;
    }
    NSDictionary *properties = (__bridge_transfer NSDictionary *)CGImageSourceCopyPropertiesAtIndex(file, 0, NULL);
    NSUInteger width = [properties[(__bridge NSString *)kCGImagePropertyPixelWidth] unsignedIntegerValue];
    NSUInteger height = [properties[(__bridge NSString *)kCGImagePropertyPixelHeight] unsignedIntegerValue];
    orientation = [properties[(__bridge NSString *)kCGImagePropertyOrientation] unsignedIntegerValue];
    longest = MAX(width, height);
    maxEdge = longest;
    originalWidth = (uint32_t)(bh_mac_orientation_swaps_axes(orientation) ? height : width);
    originalHeight = (uint32_t)(bh_mac_orientation_swaps_axes(orientation) ? width : height);
    if (width == 0u || height == 0u || longest > BH_MAC_STILL_MAX_EDGE) {
        return nil;
    }
    size_t limit = bh_mac_animation_frames(file, width, height);
    if (limit == 1u) {
        double rate = bh_mac_effective_rate(originalWidth, originalHeight, sizing);
        NSUInteger divisor = bh_mac_decode_divisor(longest, rate);
        uint64_t fullBytes = (uint64_t)originalWidth * (uint64_t)originalHeight * 4u;
        uint64_t estW = ((uint64_t)originalWidth + divisor - 1u) / divisor;
        uint64_t estH = ((uint64_t)originalHeight + divisor - 1u) / divisor;
        uint64_t estReduced = estW * estH * 4u;
        bool worthKeeping = statted && checked.st_size > 0
            && (uint64_t)checked.st_size <= BH_MAC_STILL_MAX_FILE_BYTES
            && (divisor > 1u
                ? (fullBytes > estReduced && (fullBytes - estReduced) > (uint64_t)checked.st_size)
                : (longest > BH_MAC_STILL_FULL_THRESHOLD && (uint64_t)checked.st_size * 8u <= fullBytes));
        if (worthKeeping) {
            NSData *bytes = bh_mac_read_file_bytes(path, &checked);
            if (bytes == nil) {
                return nil;
            }
            CGImageSourceRef memorySource = CGImageSourceCreateWithData((__bridge CFDataRef)bytes, NULL);
            if (memorySource == NULL) {
                return nil;
            }
            NSDictionary *memProps = (__bridge_transfer NSDictionary *)CGImageSourceCopyPropertiesAtIndex(memorySource, 0, NULL);
            NSUInteger memW = [memProps[(__bridge NSString *)kCGImagePropertyPixelWidth] unsignedIntegerValue];
            NSUInteger memH = [memProps[(__bridge NSString *)kCGImagePropertyPixelHeight] unsignedIntegerValue];
            NSUInteger memOrient = [memProps[(__bridge NSString *)kCGImagePropertyOrientation] unsignedIntegerValue];
            if (memW == 0u || memH == 0u || MAX(memW, memH) > BH_MAC_STILL_MAX_EDGE
                || bh_mac_animation_frames(memorySource, memW, memH) != 1u) {
                CFRelease(memorySource);
                return nil;
            }
            NSUInteger memLongest = MAX(memW, memH);
            uint32_t memOrigW = (uint32_t)(bh_mac_orientation_swaps_axes(memOrient) ? memH : memW);
            uint32_t memOrigH = (uint32_t)(bh_mac_orientation_swaps_axes(memOrient) ? memW : memH);
            double memRate = bh_mac_effective_rate(memOrigW, memOrigH, sizing);
            NSUInteger memDivisor = bh_mac_decode_divisor(memLongest, memRate);
            uint64_t memFullBytes = (uint64_t)memOrigW * (uint64_t)memOrigH * 4u;
            bool mayHaveAlpha = bh_mac_image_may_have_alpha(memorySource, memProps);
            uint32_t described = 0u;
            NSUInteger usedDivisor = 1u;
            atomic_fetch_add_explicit(&g_decoded_image_frames, 1u, memory_order_relaxed);
            CVPixelBufferRef buffer = bh_mac_decode_still_buffer(
                memorySource, memOrient, memLongest, memOrigW, memOrigH, memRate, memDivisor, mayHaveAlpha,
                &usedDivisor, &described);
            CFRelease(memorySource);
            if (buffer != NULL) {
                uint64_t actualBytes = bh_mac_pixel_bytes(buffer);
                bool keepBytes = usedDivisor > 1u
                    ? (memFullBytes > actualBytes && (memFullBytes - actualBytes) > (uint64_t)bytes.length)
                    : (memLongest > BH_MAC_STILL_FULL_THRESHOLD && (uint64_t)bytes.length * 8u <= memFullBytes);
                if (keepBytes || usedDivisor == 1u) {
                    [self releaseDecoder];
                    count = 1u;
                    orientation = memOrient;
                    longest = memLongest;
                    maxEdge = memLongest;
                    originalWidth = memOrigW;
                    originalHeight = memOrigH;
                    decodedDivisor = usedDivisor;
                    flags[0] = described;
                    if (keepBytes) {
                        compressedBytes = bytes;
                        atomic_fetch_add_explicit(&g_kept_image_bytes, (uint64_t)bytes.length, memory_order_relaxed);
                    }
                    BhMacImageFrame *firstFrame = [[BhMacImageFrame alloc] initWithBuffer:buffer flags:described number:0u];
                    readyBytes = bh_mac_pixel_bytes(buffer);
                    [ready addObject:firstFrame];
                    return self;
                }
                CVPixelBufferRelease(buffer);
            }
        }
    }
    [self measureFrames:limit];
    cache = count > 1u ? [NSMutableArray arrayWithCapacity:count] : nil;
    streaming = cache != nil && statted
        && bh_mac_animation_streams(count, bh_mac_animation_frame_bytes(file, width, height), (uint64_t)checked.st_size);
    if (count == 0u || ![self decodeNext]) {
        return nil;
    }
    if (count > 1u) {
        if (![cache[0] isKindOfClass:[NSData class]] || ![self holdContentsOfFile:path matching:&checked]) {
            [self decodeRemainingFrames];
        }
        [self startRefill];
    } else {
        [self releaseDecoder];
    }
    return self;
}

- (BOOL)holdContentsOfFile:(NSString *)path matching:(const struct stat *)checked {
    NSFileHandle *handle = [NSFileHandle fileHandleForReadingAtPath:path];
    NSData *contents = [handle readDataUpToLength:(NSUInteger)checked->st_size error:NULL];
    struct stat opened;
    bool unchanged = contents.length == (NSUInteger)checked->st_size && fstat(handle.fileDescriptor, &opened) == 0
        && bh_mac_same_file(checked, &opened);
    CGImageSourceRef held = unchanged ? CGImageSourceCreateWithData((__bridge CFDataRef)contents, NULL) : NULL;
    if (held == NULL) {
        return NO;
    }
    CFRelease(file);
    file = held;
    heldFileBytes = (uint64_t)contents.length;
    return YES;
}

- (void)decodeRemainingFrames {
    streaming = NO;
    for (NSUInteger index = cache.count; index < count; ++index) {
        @autoreleasepool {
            CVPixelBufferRelease([self newDecodedFrame:index]);
        }
    }
}

- (void)measureFrames:(size_t)limit {
    for (count = 0u; count < limit; ++count) {
        @autoreleasepool {
            CGImageRef image = CGImageSourceCreateImageAtIndex(file, count, NULL);
            if (image == NULL) {
                return;
            }
            CGImageRelease(image);
            delays[count] = limit > 1u ? bh_mac_animation_delay_ns(file, count) : 0u;
            cycleNs += delays[count];
        }
    }
}

- (CVPixelBufferRef)newDecodedFrame:(NSUInteger)index CF_RETURNS_RETAINED {
    atomic_fetch_add_explicit(&g_decoded_image_frames, 1u, memory_order_relaxed);
    BOOL refused = index == atomic_load_explicit(&g_refused_image_frame, memory_order_relaxed);
    CGImageRef image = refused ? NULL : bh_mac_decode_frame(file, index, orientation, longest);
    if (image != NULL && streaming && pool == NULL) {
        pool = bh_mac_new_frame_pool(CGImageGetWidth(image), CGImageGetHeight(image));
    }
    CVPixelBufferRef buffer = image != NULL ? bh_mac_new_image_buffer(image, pool) : NULL;
    CGImageRelease(image);
    if (buffer != NULL && flags[index] == 0u) {
        flags[index] = BH_MAC_FRAME_PREMULTIPLIED | (bh_mac_every_pixel_is_opaque(buffer) ? BH_MAC_FRAME_OPAQUE : 0u);
    }
    if (cache != nil && index == cache.count) {
        [self keepFrame:buffer];
    }
    return buffer;
}

- (void)keepFrame:(CVPixelBufferRef)buffer {
    id entry = [NSNull null];
    if (buffer != NULL) {
        NSData *pixels = nil;
        if (streaming && pool != NULL) {
            if (packingRoom == nil) {
                NSMutableData *room = [NSMutableData dataWithLength:bh_mac_pixel_bytes(buffer) / 2u];
                packingRoom = room;
                os_unfair_lock_lock(&lock);
                packingRoomBytes = (uint64_t)room.length;
                os_unfair_lock_unlock(&lock);
            }
            pixels = bh_mac_pack_pixels(buffer, packingRoom);
        }
        uint64_t added = pixels != nil ? (uint64_t)pixels.length : bh_mac_pixel_bytes(buffer);
        os_unfair_lock_lock(&lock);
        cacheBytes += added;
        os_unfair_lock_unlock(&lock);
        entry = pixels != nil ? (id)pixels : (__bridge id)buffer;
    }
    [cache addObject:entry];
    if (cache.count == count) {
        packingRoom = nil;
        os_unfair_lock_lock(&lock);
        packingRoomBytes = 0u;
        os_unfair_lock_unlock(&lock);
        [self releaseDecoder];
    }
}

- (CVPixelBufferRef)newCachedFrame:(NSUInteger)index CF_RETURNS_RETAINED {
    id entry = cache[index];
    if ([entry isKindOfClass:[NSData class]]) {
        return bh_mac_new_unpacked_buffer(entry, pool);
    }
    return entry == [NSNull null] ? NULL : CVPixelBufferRetain((__bridge CVPixelBufferRef)entry);
}

- (BOOL)decodeNext {
    os_unfair_lock_lock(&lock);
    if (file == NULL && wanted > decoded) {
        decoded = wanted;
    } else if (wanted >= decoded + count) {
        decoded += (wanted - decoded) / count * count;
    }
    uint64_t number = decoded;
    BOOL idle = cancelled || atomic_load_explicit(&g_image_decoding_held, memory_order_relaxed)
        || ready.count >= MIN(count, (NSUInteger)BH_MAC_ANIMATION_WINDOW_FRAMES);
    os_unfair_lock_unlock(&lock);
    if (idle) {
        return NO;
    }
    BhMacImageFrame *frame = nil;
    @autoreleasepool {
        NSUInteger index = (NSUInteger)(number % count);
        CVPixelBufferRef buffer = file == NULL ? [self newCachedFrame:index] : [self newDecodedFrame:index];
        if (buffer != NULL) {
            frame = [[BhMacImageFrame alloc] initWithBuffer:buffer flags:flags[index] number:number];
        }
    }
    os_unfair_lock_lock(&lock);
    if (frame != nil) {
        readyBytes += bh_mac_pixel_bytes(frame->buffer);
        [ready addObject:frame];
    }
    decoded = number + 1u;
    os_unfair_lock_unlock(&lock);
    return frame != nil;
}

- (void)releaseDecoder {
    if (file != NULL) {
        CFRelease(file);
        file = NULL;
    }
}

- (void)startRefill {
    dispatch_queue_attr_t background = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
    refill = dispatch_source_create(DISPATCH_SOURCE_TYPE_DATA_ADD, 0, 0, dispatch_queue_create("bloody.image", background));
    __weak BhMacImage *animation = self;
    dispatch_source_set_event_handler(refill, ^{
        BhMacImage *filling = animation;
        while ([filling decodeNext]) {
        }
    });
    dispatch_resume(refill);
    dispatch_source_merge_data(refill, 1u);
}

- (NSUInteger)frameAt:(uint64_t)position {
    NSUInteger due = 0u;
    while (due + 1u < count && position >= delays[due]) {
        position -= delays[due];
        ++due;
    }
    return due;
}

- (BhMacImageFrame *)takeFrame:(uint64_t)number {
    BhMacImageFrame *frame = nil;
    os_unfair_lock_lock(&lock);
    wanted = number;
    while (ready.count > 0u && ready[0]->number <= number) {
        frame = ready[0];
        uint64_t frameBytes = frame->buffer != NULL ? bh_mac_pixel_bytes(frame->buffer) : 0u;
        readyBytes = readyBytes >= frameBytes ? readyBytes - frameBytes : 0u;
        [ready removeObjectAtIndex:0u];
    }
    if (count == 1u && frame != nil && frame->buffer != NULL) {
        stillBufferBytes = bh_mac_pixel_bytes(frame->buffer);
    }
    BOOL starved = ready.count < MIN(count, (NSUInteger)BH_MAC_ANIMATION_WINDOW_FRAMES);
    os_unfair_lock_unlock(&lock);
    if (starved && refill != nil) {
        dispatch_source_merge_data(refill, 1u);
    }
    return frame;
}

- (void)setStillBufferBytes:(uint64_t)bytes {
    os_unfair_lock_lock(&lock);
    stillBufferBytes = bytes;
    os_unfair_lock_unlock(&lock);
}

- (uint64_t)memoryBytesWithShown:(BhMacImageFrame *)current {
    os_unfair_lock_lock(&lock);
    uint64_t total = heldFileBytes + cacheBytes + packingRoomBytes
        + (uint64_t)(compressedBytes != nil ? compressedBytes.length : 0u);
    if (count == 1u) {
        total += readyBytes + stillBufferBytes;
    } else if (streaming) {
        total += readyBytes + (current != nil && current->buffer != NULL ? bh_mac_pixel_bytes(current->buffer) : 0u);
    }
    os_unfair_lock_unlock(&lock);
    return total;
}

- (void)cancel {
    os_unfair_lock_lock(&lock);
    cancelled = YES;
    os_unfair_lock_unlock(&lock);
}

- (void)dealloc {
    if (compressedBytes != nil) {
        atomic_fetch_sub_explicit(&g_kept_image_bytes, (uint64_t)compressedBytes.length, memory_order_relaxed);
    }
    if (refill != nil) {
        dispatch_source_cancel(refill);
    }
    [self releaseDecoder];
    CVPixelBufferPoolRelease(pool);
}
@end

@interface BhMacImageSource : NSObject {
@public
    __weak BhMacSource *source;
    NSString *path;
    BOOL closed;
    os_unfair_lock playback;
    BhMacImage *image;
    BhMacImageFrame *shown;
    BhMacImageSizing sizing;
    NSUInteger shownDivisor;
    NSUInteger pendingDivisor;
    uint64_t generation;
    BOOL opening;
    BOOL preloading;
    BOOL decodingStarted;
    BOOL decodingResize;
    pthread_t decodingThread;
    pthread_override_t qosOverride;
    uint64_t startedNs;
    uint64_t pausedAtNs;
}
@end

typedef struct BhMacResizeDecoded {
    CVPixelBufferRef buffer;
    uint32_t originalWidth;
    uint32_t originalHeight;
    NSUInteger maxEdge;
    NSUInteger usedDivisor;
    uint32_t flags;
    int errorCode;
} BhMacResizeDecoded;

static BhMacResizeDecoded bh_mac_decode_resized_bytes(
    NSData *bytes,
    const BhMacImageSizing *sizing,
    NSUInteger requestedDivisor
) {
    BhMacResizeDecoded result = {0};
    if (atomic_exchange_explicit(&g_fail_next_still_resize, 0u, memory_order_relaxed) != 0u) {
        result.errorCode = ENOMEM;
        return result;
    }
    if (bytes == nil || bytes.length == 0u) {
        result.errorCode = EIO;
        return result;
    }
    CGImageSourceRef file = CGImageSourceCreateWithData((__bridge CFDataRef)bytes, NULL);
    if (file == NULL) {
        result.errorCode = EIO;
        return result;
    }
    NSDictionary *properties = (__bridge_transfer NSDictionary *)CGImageSourceCopyPropertiesAtIndex(file, 0, NULL);
    NSUInteger width = [properties[(__bridge NSString *)kCGImagePropertyPixelWidth] unsignedIntegerValue];
    NSUInteger height = [properties[(__bridge NSString *)kCGImagePropertyPixelHeight] unsignedIntegerValue];
    NSUInteger orientation = [properties[(__bridge NSString *)kCGImagePropertyOrientation] unsignedIntegerValue];
    NSUInteger longest = MAX(width, height);
    if (width == 0u || height == 0u || longest > BH_MAC_STILL_MAX_EDGE
        || bh_mac_animation_frames(file, width, height) != 1u) {
        CFRelease(file);
        result.errorCode = EIO;
        return result;
    }
    result.originalWidth = (uint32_t)(bh_mac_orientation_swaps_axes(orientation) ? height : width);
    result.originalHeight = (uint32_t)(bh_mac_orientation_swaps_axes(orientation) ? width : height);
    result.maxEdge = longest;
    double rate = bh_mac_effective_rate(result.originalWidth, result.originalHeight, sizing);
    NSUInteger divisor = requestedDivisor;
    NSUInteger needed = bh_mac_decode_divisor(longest, rate);
    if (needed < divisor) {
        divisor = needed;
    }
    if (longest <= BH_MAC_STILL_FULL_THRESHOLD) {
        divisor = 1u;
    }
    bool mayHaveAlpha = bh_mac_image_may_have_alpha(file, properties);
    atomic_fetch_add_explicit(&g_decoded_image_frames, 1u, memory_order_relaxed);
    result.buffer = bh_mac_decode_still_buffer(
        file, orientation, longest, result.originalWidth, result.originalHeight, rate, divisor, mayHaveAlpha,
        &result.usedDivisor, &result.flags);
    CFRelease(file);
    if (result.buffer == NULL) {
        result.errorCode = EIO;
    }
    return result;
}

@implementation BhMacImageSource
- (BOOL)isStarting {
    os_unfair_lock_lock(&playback);
    BOOL busy = opening || decodingResize;
    os_unfair_lock_unlock(&playback);
    return busy;
}

- (uint64_t)memoryBytes {
    os_unfair_lock_lock(&playback);
    BhMacImage *currentImage = image;
    BhMacImageFrame *currentShown = shown;
    os_unfair_lock_unlock(&playback);
    return currentImage != nil ? [currentImage memoryBytesWithShown:currentShown] : 0u;
}

- (void)startAsyncOpen:(NSString *)requested sizing:(BhMacImageSizing)activeSizing generation:(uint64_t)wantGen onQueue:(dispatch_queue_t)queue {
    __weak BhMacImageSource *weakSelf = self;
    dispatch_async(queue, ^{
        @autoreleasepool {
            BhMacImageSource *holder = weakSelf;
            if (holder == nil) {
                return;
            }
            os_unfair_lock_lock(&holder->playback);
            if (holder->closed || wantGen != holder->generation) {
                os_unfair_lock_unlock(&holder->playback);
                return;
            }
            BOOL isPreloadDecode = holder->preloading;
            holder->decodingStarted = YES;
            holder->decodingThread = pthread_self();
            os_unfair_lock_unlock(&holder->playback);
            if (isPreloadDecode && atomic_load_explicit(&g_preload_decode_pause, memory_order_acquire)) {
                os_unfair_lock_lock(&g_preload_decode_lock);
                dispatch_semaphore_t entered = g_preload_decode_entered;
                dispatch_semaphore_t release = g_preload_decode_release;
                os_unfair_lock_unlock(&g_preload_decode_lock);
                if (entered != nil && release != nil) {
                    dispatch_semaphore_signal(entered);
                    dispatch_semaphore_wait(release, DISPATCH_TIME_FOREVER);
                }
                thread_extended_info_data_t info;
                mach_msg_type_number_t infoCount = THREAD_EXTENDED_INFO_COUNT;
                if (thread_info(pthread_mach_thread_np(pthread_self()), THREAD_EXTENDED_INFO,
                                (thread_info_t)&info, &infoCount) == KERN_SUCCESS) {
                    atomic_store_explicit(&g_last_preload_priority, info.pth_priority, memory_order_release);
                }
            }
            BhMacImage *opened = [[BhMacImage alloc] initWithPath:requested sizing:&activeSizing];
            holder = weakSelf;
            if (holder == nil) {
                [opened cancel];
                return;
            }
            os_unfair_lock_lock(&holder->playback);
            holder->decodingThread = NULL;
            pthread_override_t activeOverride = holder->qosOverride;
            holder->qosOverride = NULL;
            if (activeOverride != NULL) {
                pthread_override_qos_class_end_np(activeOverride);
            }
            if (holder->closed || wantGen != holder->generation) {
                if (wantGen == holder->generation) {
                    holder->opening = NO;
                    holder->preloading = NO;
                    holder->decodingStarted = NO;
                }
                os_unfair_lock_unlock(&holder->playback);
                [opened cancel];
                return;
            }
            holder->opening = NO;
            holder->preloading = NO;
            holder->decodingStarted = NO;
            BhMacSource *activeTarget = holder->source;
            if (opened == nil || activeTarget == nil) {
                os_unfair_lock_unlock(&holder->playback);
                [opened cancel];
                bh_common_set_error("image source needs path= naming a readable PNG, JPEG, BMP, WebP or GIF file");
                if (activeTarget != nil) {
                    bh_mac_push_event(BH_EV_SOURCE_STATE, EIO, activeTarget->handle, 2u, 0u);
                }
                return;
            }
            BhMacImageFrame *first = [opened takeFrame:0u];
            uint64_t now = bh_now_ns();
            BhMacImage *replaced = holder->image;
            holder->image = opened;
            holder->shown = first;
            holder->shownDivisor = opened->decodedDivisor;
            holder->pendingDivisor = opened->decodedDivisor;
            holder->startedNs = now;
            holder->pausedAtNs = holder->pausedAtNs != 0u ? now : 0u;
            [activeTarget publishPixelBuffer:first->buffer
                                       ptsNs:now
                                       flags:first->flags
                                logicalWidth:opened->count == 1u ? opened->originalWidth : 0u
                               logicalHeight:opened->count == 1u ? opened->originalHeight : 0u];
            bool startResize = false;
            if (opened->count == 1u && opened->compressedBytes != nil
                && memcmp(&holder->sizing, &activeSizing, sizeof(activeSizing)) != 0) {
                double rate = bh_mac_effective_rate(opened->originalWidth, opened->originalHeight, &holder->sizing);
                NSUInteger needed = bh_mac_decode_divisor(opened->maxEdge, rate);
                NSUInteger targetDivisor = bh_mac_hysteresis_divisor(
                    holder->shownDivisor, needed, opened->maxEdge, rate, holder->sizing.holdShrink);
                if (targetDivisor != holder->shownDivisor) {
                    holder->pendingDivisor = targetDivisor;
                    if (!holder->decodingResize) {
                        holder->decodingResize = YES;
                        startResize = true;
                    }
                }
            }
            os_unfair_lock_unlock(&holder->playback);
            [replaced cancel];
            if (startResize) {
                dispatch_async(bh_mac_still_decode_queue(), ^{
                    [BhMacImageSource runResizeLoop:weakSelf];
                });
            }
        }
    });
}

- (void)promote {
    NSString *requested = nil;
    BhMacImageSizing activeSizing = {0};
    uint64_t wantGen = 0u;
    os_unfair_lock_lock(&playback);
    if (closed || !opening || !preloading || path == nil) {
        os_unfair_lock_unlock(&playback);
        return;
    }
    preloading = NO;
    if (!decodingStarted) {
        generation += 1u;
        wantGen = generation;
        requested = [path copy];
        activeSizing = sizing;
        atomic_fetch_add_explicit(&g_promoted_image_opens, 1u, memory_order_relaxed);
    } else if (decodingThread != NULL && qosOverride == NULL) {
        qosOverride = pthread_override_qos_class_start_np(decodingThread, QOS_CLASS_USER_INITIATED, 0);
        atomic_fetch_add_explicit(&g_promoted_image_opens, 1u, memory_order_relaxed);
    }
    os_unfair_lock_unlock(&playback);
    if (requested != nil) {
        [self startAsyncOpen:requested sizing:activeSizing generation:wantGen onQueue:bh_mac_still_decode_queue()];
    }
}

- (BOOL)apply:(NSDictionary<NSString *, NSString *> *)update {
    @synchronized(self) {
        bool hasPath = update[@"path"] != nil;
        bool hasSizing = bh_mac_has_sizing_keys(update);
        bool asyncOpen = bh_mac_setting_flag(update, @"async_open", false);
        bool preload = bh_mac_setting_flag(update, @"preload", false);
        bool promote = bh_mac_setting_flag(update, @"promote", false);
        if (!hasPath && !hasSizing && promote) {
            [self promote];
            return YES;
        }
        BhMacImageSizing parsed = {0};
        if (hasSizing && !bh_mac_parse_image_sizing(update, &parsed)) {
            return NO;
        }
        if (!hasPath && hasSizing) {
            if (promote) {
                [self promote];
            }
            return [self updateSizing:&parsed];
        }
        os_unfair_lock_lock(&playback);
        NSString *requested = hasPath ? bh_mac_setting_path(update, @"path") : [path copy];
        BOOL isClosed = closed;
        BOOL initialOpen = image == nil;
        os_unfair_lock_unlock(&playback);
        BhMacImageSizing activeSizing = hasSizing ? parsed : (BhMacImageSizing){0};
        BhMacSource *target = source;
        if (asyncOpen && hasPath && initialOpen && !isClosed && requested != nil && requested.length > 0u && target != nil) {
            os_unfair_lock_lock(&playback);
            if (closed) {
                os_unfair_lock_unlock(&playback);
                return NO;
            }
            path = [requested copy];
            sizing = activeSizing;
            generation += 1u;
            uint64_t wantGen = generation;
            opening = YES;
            preloading = preload ? YES : NO;
            decodingStarted = NO;
            if (preload && pausedAtNs == 0u) {
                pausedAtNs = bh_now_ns();
            }
            os_unfair_lock_unlock(&playback);
            dispatch_queue_t queue = preload ? bh_mac_image_preload_queue() : bh_mac_still_decode_queue();
            [self startAsyncOpen:requested sizing:activeSizing generation:wantGen onQueue:queue];
            return YES;
        }
        BhMacImage *opened = !isClosed && requested != nil ? [[BhMacImage alloc] initWithPath:requested sizing:&activeSizing] : nil;
        if (opened == nil || target == nil) {
            bh_common_set_error("image source needs path= naming a readable PNG, JPEG, BMP, WebP or GIF file");
            return NO;
        }
        [self play:opened on:target sizing:&activeSizing path:requested];
        return YES;
    }
}

- (BOOL)updateSizing:(const BhMacImageSizing *)nextSizing {
    bool startWorker = false;
    os_unfair_lock_lock(&playback);
    if (closed) {
        os_unfair_lock_unlock(&playback);
        return NO;
    }
    sizing = *nextSizing;
    if (image == nil || image->count > 1u || image->compressedBytes == nil) {
        os_unfair_lock_unlock(&playback);
        return YES;
    }
    double rate = bh_mac_effective_rate(image->originalWidth, image->originalHeight, &sizing);
    NSUInteger needed = bh_mac_decode_divisor(image->maxEdge, rate);
    NSUInteger target = bh_mac_hysteresis_divisor(shownDivisor, needed, image->maxEdge, rate, sizing.holdShrink);
    if (target == shownDivisor) {
        pendingDivisor = shownDivisor;
    } else {
        pendingDivisor = target;
        if (!decodingResize) {
            decodingResize = YES;
            startWorker = true;
        }
    }
    os_unfair_lock_unlock(&playback);
    if (startWorker) {
        __weak BhMacImageSource *weakSelf = self;
        dispatch_async(bh_mac_still_decode_queue(), ^{
            [BhMacImageSource runResizeLoop:weakSelf];
        });
    }
    return YES;
}

+ (void)runResizeLoop:(__weak BhMacImageSource *)weakSelf {
    for (;;) {
        NSData *bytes = nil;
        BhMacImageSizing wantSizing = {0};
        NSUInteger wantDivisor = 0u;
        uint64_t wantGen = 0u;
        @autoreleasepool {
            BhMacImageSource *holder = weakSelf;
            if (holder == nil) {
                return;
            }
            os_unfair_lock_lock(&holder->playback);
            if (holder->closed || holder->image == nil || holder->image->count > 1u
                || holder->image->compressedBytes == nil || holder->pendingDivisor == holder->shownDivisor) {
                holder->decodingResize = NO;
                os_unfair_lock_unlock(&holder->playback);
                return;
            }
            bytes = holder->image->compressedBytes;
            wantSizing = holder->sizing;
            wantDivisor = holder->pendingDivisor;
            wantGen = holder->generation;
            os_unfair_lock_unlock(&holder->playback);
        }
        BhMacResizeDecoded decoded = {0};
        @autoreleasepool {
            decoded = bh_mac_decode_resized_bytes(bytes, &wantSizing, wantDivisor);
        }
        BOOL keepGoing = NO;
        BhMacSource *failedTarget = nil;
        int failedCode = 0;
        bool failedGrow = false;
        @autoreleasepool {
            BhMacImageSource *holder = weakSelf;
            if (holder == nil) {
                CVPixelBufferRelease(decoded.buffer);
                return;
            }
            os_unfair_lock_lock(&holder->playback);
            if (holder->closed) {
                holder->decodingResize = NO;
                os_unfair_lock_unlock(&holder->playback);
                CVPixelBufferRelease(decoded.buffer);
                return;
            }
            if (wantGen != holder->generation) {
                os_unfair_lock_unlock(&holder->playback);
                CVPixelBufferRelease(decoded.buffer);
                continue;
            }
            if (decoded.buffer == NULL) {
                failedGrow = wantDivisor < holder->shownDivisor;
                if (holder->pendingDivisor == wantDivisor) {
                    holder->pendingDivisor = holder->shownDivisor;
                }
                keepGoing = holder->pendingDivisor != holder->shownDivisor;
                holder->decodingResize = keepGoing;
                failedTarget = holder->source;
                failedCode = decoded.errorCode != 0 ? decoded.errorCode : EIO;
                os_unfair_lock_unlock(&holder->playback);
                bh_common_set_error("image resize decode failed");
                if (failedTarget != nil) {
                    bh_mac_push_event(BH_EV_SOURCE_STATE, (uint32_t)failedCode, failedTarget->handle, failedGrow ? 1u : 0u, 0u);
                }
                if (!keepGoing) {
                    return;
                }
                continue;
            }
            if (holder->pendingDivisor != wantDivisor
                && (holder->pendingDivisor < wantDivisor || holder->pendingDivisor == holder->shownDivisor)) {
                os_unfair_lock_unlock(&holder->playback);
                CVPixelBufferRelease(decoded.buffer);
                continue;
            }
            BhMacSource *target = holder->source;
            if (target == nil || holder->image == nil || holder->image->count > 1u) {
                holder->decodingResize = NO;
                os_unfair_lock_unlock(&holder->playback);
                CVPixelBufferRelease(decoded.buffer);
                return;
            }
            BhMacImageFrame *next = [[BhMacImageFrame alloc] initWithBuffer:decoded.buffer flags:decoded.flags number:0u];
            holder->image->originalWidth = decoded.originalWidth;
            holder->image->originalHeight = decoded.originalHeight;
            holder->image->maxEdge = decoded.maxEdge;
            holder->image->decodedDivisor = decoded.usedDivisor;
            holder->shown = next;
            holder->shownDivisor = decoded.usedDivisor;
            [holder->image setStillBufferBytes:bh_mac_pixel_bytes(next->buffer)];
            if (holder->pendingDivisor == wantDivisor) {
                holder->pendingDivisor = decoded.usedDivisor;
            }
            [target publishPixelBuffer:next->buffer
                                 ptsNs:bh_now_ns()
                                 flags:next->flags
                          logicalWidth:decoded.originalWidth
                         logicalHeight:decoded.originalHeight];
            keepGoing = holder->pendingDivisor != holder->shownDivisor;
            holder->decodingResize = keepGoing;
            os_unfair_lock_unlock(&holder->playback);
        }
        if (!keepGoing) {
            return;
        }
    }
}

- (void)play:(BhMacImage *)opened on:(BhMacSource *)target sizing:(const BhMacImageSizing *)nextSizing path:(NSString *)nextPath {
    BhMacImageFrame *first = [opened takeFrame:0u];
    uint64_t now = bh_now_ns();
    os_unfair_lock_lock(&playback);
    path = [nextPath copy];
    if (nextSizing != NULL) {
        sizing = *nextSizing;
    } else {
        memset(&sizing, 0, sizeof(sizing));
    }
    generation += 1u;
    opening = NO;
    preloading = NO;
    decodingStarted = NO;
    BhMacImage *replaced = image;
    image = opened;
    shown = first;
    shownDivisor = opened->decodedDivisor;
    pendingDivisor = opened->decodedDivisor;
    startedNs = now;
    pausedAtNs = pausedAtNs != 0u ? now : 0u;
    [target publishPixelBuffer:first->buffer
                         ptsNs:now
                         flags:first->flags
                  logicalWidth:opened->count == 1u ? opened->originalWidth : 0u
                 logicalHeight:opened->count == 1u ? opened->originalHeight : 0u];
    os_unfair_lock_unlock(&playback);
    [replaced cancel];
}

- (void)advanceTo:(uint64_t)now {
    os_unfair_lock_lock(&playback);
    if (image != nil && image->count > 1u && pausedAtNs == 0u && now > startedNs) {
        uint64_t elapsed = now - startedNs;
        uint64_t number = elapsed / image->cycleNs * image->count + [image frameAt:elapsed % image->cycleNs];
        BhMacImageFrame *due = [image takeFrame:number];
        if (due != nil && due != shown) {
            shown = due;
            [source publishPixelBuffer:due->buffer ptsNs:now flags:due->flags];
        }
    }
    os_unfair_lock_unlock(&playback);
}

- (void)setActive:(BOOL)active {
    uint64_t now = bh_now_ns();
    os_unfair_lock_lock(&playback);
    if (!active && pausedAtNs == 0u) {
        pausedAtNs = now;
    } else if (active && pausedAtNs != 0u) {
        startedNs += now - pausedAtNs;
        pausedAtNs = 0u;
    }
    os_unfair_lock_unlock(&playback);
    if (active) {
        [self promote];
    }
}

- (void)close {
    @synchronized(self) {
        os_unfair_lock_lock(&playback);
        closed = YES;
        generation += 1u;
        os_unfair_lock_unlock(&playback);
        [image cancel];
    }
}
@end

bool bh_mac_image_attach(BhMacSource *source, NSDictionary<NSString *, NSString *> *settings) {
    BhMacImageSource *image = [[BhMacImageSource alloc] init];
    image->source = source;
    image->playback = OS_UNFAIR_LOCK_INIT;
    bh_mac_source_on_starting(source, ^BOOL {
        return [image isStarting];
    });
    bh_mac_source_on_memory_bytes(source, ^uint64_t {
        return [image memoryBytes];
    });
    bh_mac_source_on_tick(source, ^(uint64_t nowNs) {
        [image advanceTo:nowNs];
    });
    if (![image apply:settings]) {
        return false;
    }
    return bh_mac_source_install(source, ^(BOOL active) {
        [image setActive:active];
    }, ^{
        [image close];
    }, ^BOOL(NSDictionary<NSString *, NSString *> *update) {
        return [image apply:update];
    });
}

static NSData *bh_mac_png_data(const uint8_t *rgba, size_t length, uint32_t width, uint32_t height) {
    CGDataProviderRef provider = CGDataProviderCreateWithData(NULL, rgba, length, NULL);
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGImageRef image = CGImageCreate(width, height, 8u, 32u, (size_t)width * 4u, space,
                                     (CGBitmapInfo)kCGImageAlphaLast | kCGBitmapByteOrder32Big, provider, NULL, false,
                                     kCGRenderingIntentDefault);
    CGColorSpaceRelease(space);
    CGDataProviderRelease(provider);
    NSMutableData *png = [NSMutableData data];
    CGImageDestinationRef file = image != NULL
        ? CGImageDestinationCreateWithData((__bridge CFMutableDataRef)png, CFSTR("public.png"), 1u, NULL)
        : NULL;
    bool encoded = false;
    if (file != NULL) {
        CGImageDestinationAddImage(file, image, NULL);
        encoded = CGImageDestinationFinalize(file);
        CFRelease(file);
    }
    CGImageRelease(image);
    return encoded && png.length > 0u ? png : nil;
}

uint32_t bh_img_encode_png(const uint8_t *rgba, size_t rgba_len, uint32_t width, uint32_t height, uint8_t *out, size_t cap,
                           uint64_t *written_out) {
    if (written_out == NULL) {
        bh_common_set_error("PNG encoding needs a length output");
        return 0u;
    }
    *written_out = 0u;
    if (rgba == NULL || width == 0u || height == 0u || width > BH_MAC_STILL_MAX_EDGE || height > BH_MAC_STILL_MAX_EDGE
        || rgba_len != (size_t)width * height * 4u) {
        bh_common_set_error("PNG encoding needs width*height*4 bytes of RGBA8 up to 16384 pixels a side");
        return 0u;
    }
    @autoreleasepool {
        NSData *png = bh_mac_png_data(rgba, rgba_len, width, height);
        if (png == nil) {
            bh_common_set_error("ImageIO could not encode the PNG");
            return 0u;
        }
        *written_out = png.length;
        if (out == NULL || png.length > cap) {
            bh_common_set_error("PNG output buffer is too small");
            return 0u;
        }
        memcpy(out, png.bytes, png.length);
        return 1u;
    }
}
