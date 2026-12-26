#import <AVFoundation/AVFoundation.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#include <stdatomic.h>
#include <string.h>
#import "mac_internal.h"

#define BH_MAC_SOURCE_HIDE_CURSOR 1u
#define BH_MAC_CAPTURE_TIMEOUT_SECONDS 5.0
#define BH_MAC_CAPTURE_TIMEOUT_NS 5000000000ull
#define BH_MAC_AUDIO_CHANNELS_MAX 2u
#define BH_MAC_UNCOMPARED_FRAMES_MAX 8u

typedef void (^BhMacCaptureChange)(BOOL active, void (^finished)(NSError *error));

@interface BhMacCaptureSwitch : NSObject {
    BhMacCaptureChange _change;
    dispatch_queue_t _changes;
    dispatch_group_t _stopped;
    dispatch_group_t _predecessor;
    uint64_t _source;
    uint64_t _request;
    uint64_t _requestedNs;
    BOOL _wanted;
    BOOL _running;
    BOOL _changing;
    BOOL _failed;
    BOOL _closed;
}
- (instancetype)initWithSource:(uint64_t)source
                       stopped:(dispatch_group_t)stopped
                   predecessor:(dispatch_group_t)predecessor
                        change:(BhMacCaptureChange)change;
- (void)setActive:(BOOL)active;
- (BOOL)isStarting;
- (void)close;
@end

static dispatch_group_t bh_mac_closing_captures(void) {
    static dispatch_group_t closings;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        closings = dispatch_group_create();
    });
    return closings;
}

static dispatch_time_t bh_mac_capture_deadline(void) {
    return dispatch_time(DISPATCH_TIME_NOW, (int64_t)BH_MAC_CAPTURE_TIMEOUT_NS);
}

void bh_mac_captures_wait_closed(void) {
    dispatch_group_wait(bh_mac_closing_captures(), bh_mac_capture_deadline());
}

@implementation BhMacCaptureSwitch
- (instancetype)initWithSource:(uint64_t)source
                       stopped:(dispatch_group_t)stopped
                   predecessor:(dispatch_group_t)predecessor
                        change:(BhMacCaptureChange)change {
    self = [super init];
    if (self != nil) {
        _source = source;
        _change = change;
        _changes = dispatch_queue_create("bloody.capture.switch", dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL_WITH_AUTORELEASE_POOL, QOS_CLASS_USER_INITIATED, 0));
        _stopped = stopped;
        _predecessor = predecessor;
        _wanted = YES;
        _running = predecessor == nil;
        if (predecessor != nil) {
            dispatch_group_enter(stopped);
            [self requestLocked:YES];
        }
    }
    return self;
}

- (void)requestLocked:(BOOL)active {
    _wanted = active;
    _failed = NO;
    _request += 1u;
    _requestedNs = bh_now_ns();
    [self settleLocked];
}

- (void)settleLocked {
    if (_changing) {
        return;
    }
    if (_wanted == _running || _failed) {
        if (_closed && _stopped != nil) {
            bh_mac_activity_release();
            dispatch_group_leave(_stopped);
            dispatch_group_leave(bh_mac_closing_captures());
            _stopped = nil;
        }
        return;
    }
    BOOL active = _wanted;
    uint64_t request = _request;
    _changing = YES;
    dispatch_async(_changes, ^{
        if (![self isWantedAfterPredecessor]) {
            [self finishChange:NO request:request error:nil];
            return;
        }
        self->_change(active, ^(NSError *error) {
            [self finishChange:active request:request error:error];
        });
    });
}

- (BOOL)isWantedAfterPredecessor {
    if (_predecessor == nil) {
        return YES;
    }
    dispatch_group_wait(_predecessor, bh_mac_capture_deadline());
    _predecessor = nil;
    @synchronized(self) {
        dispatch_group_leave(_stopped);
        return _wanted;
    }
}

- (void)finishChange:(BOOL)active request:(uint64_t)request error:(NSError *)error {
    BOOL failed = active && error != nil;
    @synchronized(self) {
        if (failed && !_closed) {
            bh_mac_push_event(BH_EV_SOURCE_STATE, (uint32_t)error.code, _source, 0u, 0u);
        }
        _changing = NO;
        _running = active && !failed;
        _failed = failed && request == _request;
        [self settleLocked];
    }
}

- (void)setActive:(BOOL)active {
    @synchronized(self) {
        if (!_closed && (_wanted != active || _failed)) {
            [self requestLocked:active];
        }
    }
}

- (BOOL)isStarting {
    @synchronized(self) {
        return _wanted && (_changing || !_running) && !_failed && bh_now_ns() - _requestedNs < BH_MAC_CAPTURE_TIMEOUT_NS;
    }
}

- (void)close {
    @synchronized(self) {
        if (_closed) {
            return;
        }
        _closed = YES;
        dispatch_group_enter(bh_mac_closing_captures());
        dispatch_group_enter(_stopped);
        [self requestLocked:NO];
    }
}
@end

static NSMutableDictionary<NSString *, dispatch_group_t> *bh_mac_camera_stops(void) {
    static NSMutableDictionary<NSString *, dispatch_group_t> *stops;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        stops = [NSMutableDictionary dictionary];
    });
    return stops;
}

static dispatch_group_t bh_mac_stopping_camera(NSString *camera) {
    NSMutableDictionary<NSString *, dispatch_group_t> *stops = bh_mac_camera_stops();
    @synchronized(stops) {
        dispatch_group_t stopped = stops[camera];
        return stopped != nil && dispatch_group_wait(stopped, DISPATCH_TIME_NOW) != 0 ? stopped : nil;
    }
}

static bool bh_mac_install_switch(BhMacSource *source, dispatch_group_t stopped, dispatch_group_t predecessor, BhMacCaptureChange change) {
    BhMacCaptureSwitch *control = [[BhMacCaptureSwitch alloc] initWithSource:source->handle
                                                                      stopped:stopped
                                                                  predecessor:predecessor
                                                                       change:change];
    bh_mac_activity_retain();
    bool installed = bh_mac_source_install(source, ^(BOOL active) {
        [control setActive:active];
    }, ^{
        [control close];
    }, nil);
    bh_mac_source_on_starting(source, ^BOOL {
        return [control isStarting];
    });
    return installed;
}

static bool bh_mac_install_camera(BhMacSource *source, NSString *camera, dispatch_group_t predecessor, BhMacCaptureChange change) {
    dispatch_group_t stopped = dispatch_group_create();
    NSMutableDictionary<NSString *, dispatch_group_t> *stops = bh_mac_camera_stops();
    @synchronized(stops) {
        stops[camera] = stopped;
    }
    return bh_mac_install_switch(source, stopped, predecessor, change);
}

static bool bh_mac_packed_float_audio(CMSampleBufferRef sample) {
    CMFormatDescriptionRef format = CMSampleBufferGetFormatDescription(sample);
    const AudioStreamBasicDescription *layout = format != NULL ? CMAudioFormatDescriptionGetStreamBasicDescription(format) : NULL;
    AudioFormatFlags required = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    return layout != NULL && layout->mFormatID == kAudioFormatLinearPCM && layout->mBitsPerChannel == 32u
        && (layout->mFormatFlags & (required | kAudioFormatFlagIsBigEndian)) == required;
}

static uint32_t bh_mac_audio_lanes(const AudioBufferList *list, size_t frames) {
    uint32_t lanes = 0u;
    for (UInt32 plane = 0; plane < list->mNumberBuffers; ++plane) {
        const AudioBuffer *buffer = &list->mBuffers[plane];
        if (buffer->mData == NULL || buffer->mNumberChannels == 0u
            || buffer->mDataByteSize < frames * buffer->mNumberChannels * sizeof(float)) {
            return 0u;
        }
        lanes += buffer->mNumberChannels;
    }
    return lanes;
}

static void bh_mac_mix_lanes(const AudioBufferList *list, uint32_t lanes, size_t frames, uint32_t channels, float *mixed) {
    float gain = channels == 1u ? 1.0f / (float)lanes : 1.0f;
    memset(mixed, 0, frames * channels * sizeof(float));
    uint32_t lane = 0u;
    for (UInt32 plane = 0; plane < list->mNumberBuffers; ++plane) {
        const AudioBuffer *buffer = &list->mBuffers[plane];
        const float *samples = buffer->mData;
        for (UInt32 offset = 0; offset < buffer->mNumberChannels; ++offset, ++lane) {
            uint32_t first = lanes == 1u || channels == 1u ? 0u : lane;
            uint32_t last = lanes == 1u ? channels : MIN(first + 1u, channels);
            for (uint32_t channel = first; channel < last; ++channel) {
                for (size_t frame = 0; frame < frames; ++frame) {
                    mixed[frame * channels + channel] += samples[frame * buffer->mNumberChannels + offset] * gain;
                }
            }
        }
    }
}

static NSString *const BH_MAC_COMPARE_SHADER = @""
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "vertex float4 bh_cover(uint vertexId [[vertex_id]]) {\n"
    "    return float4(float((vertexId << 1) & 2) * 2.0 - 1.0, float(vertexId & 2) * 2.0 - 1.0, 0.0, 1.0);\n"
    "}\n"
    "fragment void bh_find_difference(float4 position [[position]], texture2d<uint> published [[texture(0)]], texture2d<uint> captured [[texture(1)]], device atomic_uint &different [[buffer(0)]]) {\n"
    "    uint2 pixel = uint2(position.xy);\n"
    "    if (published.read(pixel).r != captured.read(pixel).r) { atomic_store_explicit(&different, 1u, memory_order_relaxed); }\n"
    "}\n";

static id<MTLRenderPipelineState> g_compare_pipeline;
static double g_compare_timeout_seconds = 0.016;

static bool bh_mac_compare_start(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        id<MTLDevice> device = bh_mac_device();
        NSError *error = nil;
        id<MTLLibrary> library = [device newLibraryWithSource:BH_MAC_COMPARE_SHADER options:nil error:&error];
        MTLRenderPipelineDescriptor *descriptor = [[MTLRenderPipelineDescriptor alloc] init];
        descriptor.vertexFunction = [library newFunctionWithName:@"bh_cover"];
        descriptor.fragmentFunction = [library newFunctionWithName:@"bh_find_difference"];
        g_compare_pipeline = library != nil ? [device newRenderPipelineStateWithDescriptor:descriptor error:&error] : nil;
        if (g_compare_pipeline == nil) {
            NSLog(@"bloody host: capture compare pipeline build failed: %@", error);
        }
    });
    return g_compare_pipeline != nil;
}

static id<MTLTexture> bh_mac_pixel_words(CVPixelBufferRef buffer) {
    MTLTextureDescriptor *descriptor =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Uint
                                                           width:CVPixelBufferGetWidth(buffer)
                                                          height:CVPixelBufferGetHeight(buffer)
                                                       mipmapped:NO];
    descriptor.usage = MTLTextureUsageShaderRead;
    return [bh_mac_device() newTextureWithDescriptor:descriptor iosurface:CVPixelBufferGetIOSurface(buffer) plane:0];
}

static bool bh_mac_comparable(CVPixelBufferRef published, CVPixelBufferRef captured) {
    return CVPixelBufferGetIOSurface(captured) != NULL
        && CVPixelBufferGetPixelFormatType(captured) == kCVPixelFormatType_32BGRA
        && CVPixelBufferGetPixelFormatType(published) == kCVPixelFormatType_32BGRA
        && CVPixelBufferGetWidth(published) == CVPixelBufferGetWidth(captured)
        && CVPixelBufferGetHeight(published) == CVPixelBufferGetHeight(captured);
}

@interface BhMacRepeatFilter : NSObject {
    id<MTLCommandQueue> _compares;
    id<MTLCommandBuffer> _unfinishedCompare;
    BhMacFrame *_published;
    uint64_t _publishedRun;
    uint32_t _uncomparedFrames;
    uint32_t _uncomparedLeft;
}
- (BOOL)repeatsPublished:(CVPixelBufferRef)buffer run:(uint64_t)run;
- (void)forgetPublished;
@end

@implementation BhMacRepeatFilter
- (BOOL)isStillComparing {
    if (_unfinishedCompare != nil && _unfinishedCompare.status >= MTLCommandBufferStatusCompleted) {
        _unfinishedCompare = nil;
    }
    return _unfinishedCompare != nil;
}

- (BOOL)provesEqual:(CVPixelBufferRef)captured {
    if (!bh_mac_compare_start() || [self isStillComparing]) {
        return NO;
    }
    if (_compares == nil) {
        _compares = [bh_mac_device() newCommandQueue];
    }
    id<MTLTexture> before = bh_mac_pixel_words(_published->pixelBuffer);
    id<MTLTexture> after = bh_mac_pixel_words(captured);
    uint32_t same = 0u;
    id<MTLBuffer> different = [bh_mac_device() newBufferWithBytes:&same length:sizeof(same) options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> commands = [_compares commandBuffer];
    MTLRenderPassDescriptor *area = [MTLRenderPassDescriptor renderPassDescriptor];
    area.renderTargetWidth = CVPixelBufferGetWidth(captured);
    area.renderTargetHeight = CVPixelBufferGetHeight(captured);
    area.defaultRasterSampleCount = 1u;
    id<MTLRenderCommandEncoder> render = [commands renderCommandEncoderWithDescriptor:area];
    if (before == nil || after == nil || different == nil || render == nil) {
        [render endEncoding];
        return NO;
    }
    [render setRenderPipelineState:g_compare_pipeline];
    [render setFragmentTexture:before atIndex:0];
    [render setFragmentTexture:after atIndex:1];
    [render setFragmentBuffer:different offset:0 atIndex:0];
    [render drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [render endEncoding];
    dispatch_semaphore_t finished = dispatch_semaphore_create(0);
    [commands addCompletedHandler:^(id<MTLCommandBuffer> completed) {
        (void)completed;
        dispatch_semaphore_signal(finished);
    }];
    [commands commit];
    if (!bh_mac_wait_semaphore(finished, g_compare_timeout_seconds)) {
        _unfinishedCompare = commands;
        return NO;
    }
    return commands.status == MTLCommandBufferStatusCompleted && *(const uint32_t *)different.contents == same;
}

- (BOOL)repeatsPublished:(CVPixelBufferRef)buffer run:(uint64_t)run {
    if (_published == nil || _publishedRun != run || !bh_mac_comparable(_published->pixelBuffer, buffer)) {
        _uncomparedFrames = 0u;
        _uncomparedLeft = 0u;
    } else if (_uncomparedLeft > 0u) {
        _uncomparedLeft -= 1u;
    } else if ([self provesEqual:buffer]) {
        _uncomparedFrames = 0u;
        return YES;
    } else {
        _uncomparedFrames = MIN(MAX(_uncomparedFrames * 2u, 1u), BH_MAC_UNCOMPARED_FRAMES_MAX);
        _uncomparedLeft = _uncomparedFrames;
    }
    _published = bh_mac_frame_create(buffer);
    _publishedRun = run;
    return NO;
}

- (void)forgetPublished {
    _published = nil;
}
@end

@interface BhMacScreenStream : NSObject <SCStreamOutput, SCStreamDelegate> {
@public
    __weak BhMacSource *source;
    SCStream *stream;
    dispatch_queue_t frames;
    uint64_t sourceHandle;
    BhMacPcmSink sink;
    uint32_t channels;
    NSMutableData *interleaved;
    BhMacRepeatFilter *repeats;
    BOOL capturesDisplay;
    _Atomic uint64_t captureRun;
}
- (void)changeCapture:(BOOL)active finished:(void (^)(NSError *error))finished;
@end

static bool bh_mac_is_unscaled_display(NSDictionary<SCStreamFrameInfo, id> *info, CVPixelBufferRef buffer) {
    CGRect content = CGRectZero;
    CFDictionaryRef rectangle = (__bridge CFDictionaryRef)info[SCStreamFrameInfoContentRect];
    if (rectangle == NULL || !CGRectMakeWithDictionaryRepresentation(rectangle, &content)) {
        return false;
    }
    double pixelsPerPoint = [info[SCStreamFrameInfoScaleFactor] doubleValue];
    return [info[SCStreamFrameInfoContentScale] doubleValue] == 1.0 && content.origin.x == 0.0 && content.origin.y == 0.0
        && content.size.width * pixelsPerPoint == (double)CVPixelBufferGetWidth(buffer)
        && content.size.height * pixelsPerPoint == (double)CVPixelBufferGetHeight(buffer);
}

@implementation BhMacScreenStream
- (void)changeCapture:(BOOL)active finished:(void (^)(NSError *error))finished {
    atomic_fetch_add(&captureRun, 1u);
    if (active) {
        [stream startCaptureWithCompletionHandler:finished];
    } else {
        [stream stopCaptureWithCompletionHandler:finished];
    }
}

- (void)deliverAudio:(CMSampleBufferRef)sample {
    CMItemCount sampleFrames = CMSampleBufferGetNumSamples(sample);
    CMTime pts = CMTimeConvertScale(CMSampleBufferGetPresentationTimeStamp(sample), (int32_t)BH_MAC_NS_PER_SECOND,
                                    kCMTimeRoundingMethod_RoundHalfAwayFromZero);
    if (sampleFrames <= 0 || !CMTIME_IS_NUMERIC(pts) || pts.value < 0 || !bh_mac_packed_float_audio(sample)) {
        return;
    }
    struct {
        AudioBufferList list;
        AudioBuffer overflow[BH_MAC_AUDIO_CHANNELS_MAX - 1u];
    } planes;
    CMBlockBufferRef block = NULL;
    OSStatus status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
        sample, NULL, &planes.list, sizeof(planes), NULL, NULL, kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment, &block);
    size_t frameCount = (size_t)sampleFrames;
    uint32_t lanes = status == noErr ? bh_mac_audio_lanes(&planes.list, frameCount) : 0u;
    if (lanes > 0u) {
        [interleaved setLength:frameCount * channels * sizeof(float)];
        bh_mac_mix_lanes(&planes.list, lanes, frameCount, channels, interleaved.mutableBytes);
        sink(interleaved.mutableBytes, frameCount, (uint64_t)pts.value);
    }
    if (block != NULL) {
        CFRelease(block);
    }
}

- (void)stream:(SCStream *)capture didOutputSampleBuffer:(CMSampleBufferRef)sample ofType:(SCStreamOutputType)type {
    if (type == SCStreamOutputTypeAudio && sink != nil) {
        @autoreleasepool {
            [self deliverAudio:sample];
        }
        return;
    }
    if (type != SCStreamOutputTypeScreen || sink != nil) {
        return;
    }
    @autoreleasepool {
        NSArray *attachments = (__bridge NSArray *)CMSampleBufferGetSampleAttachmentsArray(sample, false);
        NSNumber *status = attachments.firstObject[SCStreamFrameInfoStatus];
        CVPixelBufferRef buffer = CMSampleBufferGetImageBuffer(sample);
        if (status.integerValue != SCFrameStatusComplete || buffer == NULL) {
            return;
        }
        uint64_t run = atomic_load(&captureRun);
        BOOL repeated = [repeats repeatsPublished:buffer run:run];
        if (atomic_load(&captureRun) != run) {
            [repeats forgetPublished];
            return;
        }
        if (repeated) {
            return;
        }
        CMTime pts = CMTimeConvertScale(CMSampleBufferGetPresentationTimeStamp(sample), (int32_t)BH_MAC_NS_PER_SECOND,
                                        kCMTimeRoundingMethod_RoundHalfAwayFromZero);
        bool isOpaque = capturesDisplay && bh_mac_is_unscaled_display(attachments.firstObject, buffer);
        [source publishPixelBuffer:buffer
                             ptsNs:(uint64_t)pts.value
                             flags:BH_MAC_FRAME_PREMULTIPLIED | (isOpaque ? BH_MAC_FRAME_OPAQUE : 0u)];
    }
}

- (void)stream:(SCStream *)capture didStopWithError:(NSError *)error {
    bh_mac_push_event(sink != nil ? BH_EV_DEVICE_CHANGE : BH_EV_SOURCE_STATE, (uint32_t)error.code, sourceHandle, 0u, 0u);
}
@end

static SCShareableContent *bh_mac_shareable_content(void) {
    if (!CGPreflightScreenCaptureAccess()) {
        bh_common_set_error("screen recording permission is not granted");
        bh_mac_push_event(BH_EV_PERMISSION, 0u, 0u, BH_MAC_PERMISSION_SCREEN, 0u);
        return nil;
    }
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block SCShareableContent *result = nil;
    [SCShareableContent getShareableContentExcludingDesktopWindows:YES
                                               onScreenWindowsOnly:NO
                                                 completionHandler:^(SCShareableContent *content, NSError *error) {
        result = error == nil ? content : nil;
        dispatch_semaphore_signal(done);
    }];
    if (!bh_mac_wait_semaphore(done, BH_MAC_CAPTURE_TIMEOUT_SECONDS) || result == nil) {
        bh_common_set_error("ScreenCaptureKit did not list shareable content");
        return nil;
    }
    return result;
}

uint64_t bh_mac_enum_windows(BhDevice *out, size_t cap) {
    SCShareableContent *content = bh_mac_shareable_content();
    uint64_t count = 0;
    for (SCWindow *window in content.windows) {
        if (window.windowLayer != 0 || window.title.length == 0 || window.owningApplication == nil) {
            continue;
        }
        if (out != NULL && count < cap) {
            BhDevice *device = &out[count];
            memset(device, 0, sizeof(*device));
            device->id = window.windowID;
            device->kind = BH_SRC_WINDOW;
            device->flags = window.onScreen ? 1u : 0u;
            device->w = (uint32_t)window.frame.size.width;
            device->h = (uint32_t)window.frame.size.height;
            bh_mac_copy_text(device->name, sizeof(device->name),
                             [NSString stringWithFormat:@"%@ - %@", window.owningApplication.applicationName, window.title]);
            bh_mac_copy_text(device->uid, sizeof(device->uid),
                             [NSString stringWithFormat:@"window:%u:%@", window.windowID,
                                                        window.owningApplication.bundleIdentifier]);
        }
        count += 1u;
    }
    return count;
}

static bool bh_mac_owns_normal_window(SCShareableContent *content, SCRunningApplication *application) {
    for (SCWindow *window in content.windows) {
        if (window.windowLayer == 0 && window.title.length > 0
            && window.owningApplication.processID == application.processID) {
            return true;
        }
    }
    return false;
}

static uint64_t bh_mac_list_apps(bool require_normal_window, BhDevice *out, size_t cap) {
    SCShareableContent *content = bh_mac_shareable_content();
    uint64_t count = 0;
    for (SCRunningApplication *application in content.applications) {
        bool hasNormalWindow = application.applicationName.length > 0 && bh_mac_owns_normal_window(content, application);
        if (require_normal_window ? !hasNormalWindow
                                  : (application.applicationName.length == 0 && application.bundleIdentifier.length == 0)) {
            continue;
        }
        if (out != NULL && count < cap) {
            BhDevice *device = &out[count];
            memset(device, 0, sizeof(*device));
            device->id = (uint64_t)application.processID;
            device->kind = BH_SRC_APP;
            device->flags = hasNormalWindow ? 1u : 0u;
            bh_mac_copy_text(device->name, sizeof(device->name), application.applicationName);
            bh_mac_copy_text(device->uid, sizeof(device->uid), application.bundleIdentifier);
        }
        count += 1u;
    }
    return count;
}

uint64_t bh_mac_enum_apps(BhDevice *out, size_t cap) {
    return bh_mac_list_apps(true, out, cap);
}

uint64_t bh_mac_enum_all_apps(BhDevice *out, size_t cap) {
    return bh_mac_list_apps(false, out, cap);
}

static NSArray<SCRunningApplication *> *bh_mac_applications(SCShareableContent *content, pid_t process, NSString *bundle) {
    NSMutableArray<SCRunningApplication *> *matches = [NSMutableArray array];
    for (SCRunningApplication *application in content.applications) {
        if (bundle != nil ? [application.bundleIdentifier isEqualToString:bundle] : application.processID == process) {
            [matches addObject:application];
        }
    }
    return matches;
}

static SCDisplay *bh_mac_display(SCShareableContent *content, CGDirectDisplayID wanted) {
    for (SCDisplay *display in content.displays) {
        if (display.displayID == wanted) {
            return display;
        }
    }
    return nil;
}

static CGSize bh_mac_display_pixels(SCDisplay *display) {
    CGDisplayModeRef mode = CGDisplayCopyDisplayMode(display.displayID);
    CGSize pixels = mode != NULL ? CGSizeMake(CGDisplayModeGetPixelWidth(mode), CGDisplayModeGetPixelHeight(mode))
                                 : CGSizeMake(display.width, display.height);
    CGDisplayModeRelease(mode);
    return pixels;
}

static double bh_mac_visible_area(SCShareableContent *content, SCDisplay *display, NSArray<SCRunningApplication *> *applications) {
    double area = 0.0;
    for (SCWindow *window in content.windows) {
        if (!window.onScreen || window.windowLayer != 0) {
            continue;
        }
        for (SCRunningApplication *application in applications) {
            if (window.owningApplication.processID == application.processID) {
                CGRect visible = CGRectIntersection(window.frame, display.frame);
                area += CGRectIsNull(visible) ? 0.0 : visible.size.width * visible.size.height;
                break;
            }
        }
    }
    return area;
}

static SCDisplay *bh_mac_application_display(SCShareableContent *content, NSArray<SCRunningApplication *> *applications) {
    SCDisplay *chosen = bh_mac_display(content, CGMainDisplayID()) ?: content.displays.firstObject;
    double largest = chosen != nil ? bh_mac_visible_area(content, chosen, applications) : 0.0;
    for (SCDisplay *display in content.displays) {
        double area = bh_mac_visible_area(content, display, applications);
        if (area > largest) {
            chosen = display;
            largest = area;
        }
    }
    if (chosen == nil) {
        bh_common_set_error("no display is available for capture");
    }
    return chosen;
}

static bool bh_mac_window_matches(SCWindow *window, const BhSourceDesc *desc, NSString *identifier) {
    if (window.windowID != (CGWindowID)desc->device) {
        return false;
    }
    if (identifier == nil || identifier.length <= 7u || ![identifier.lowercaseString hasPrefix:@"window:"]) {
        return true;
    }
    NSRange separator = [identifier rangeOfString:@":" options:0 range:NSMakeRange(7u, identifier.length - 7u)];
    if (separator.location == NSNotFound || separator.location == 7u || separator.location + 1u >= identifier.length) {
        return true;
    }
    for (NSUInteger index = 7u; index < separator.location; index += 1u) {
        unichar ch = [identifier characterAtIndex:index];
        if (ch < '0' || ch > '9') {
            return true;
        }
    }
    NSString *expectedBundle = [identifier substringFromIndex:separator.location + 1u];
    NSString *ownerBundle = window.owningApplication.bundleIdentifier;
    if ([expectedBundle isEqualToString:@"(null)"]) {
        return ownerBundle == nil;
    }
    return ownerBundle != nil && [ownerBundle caseInsensitiveCompare:expectedBundle] == NSOrderedSame;
}

static SCContentFilter *bh_mac_filter(SCShareableContent *content, const BhSourceDesc *desc, NSString *identifier, CGSize *pixels) {
    if (desc->kind == BH_SRC_APP) {
        NSArray<SCRunningApplication *> *applications = bh_mac_applications(content, (pid_t)desc->device, identifier);
        if (applications.count == 0u) {
            bh_common_set_error("requested application is not running");
            return nil;
        }
        SCDisplay *display = bh_mac_application_display(content, applications);
        if (display == nil) {
            return nil;
        }
        *pixels = bh_mac_display_pixels(display);
        return [[SCContentFilter alloc] initWithDisplay:display includingApplications:applications exceptingWindows:@[]];
    }
    if (desc->kind == BH_SRC_DISPLAY) {
        CGDirectDisplayID wanted = desc->device != 0u ? (CGDirectDisplayID)desc->device : CGMainDisplayID();
        SCDisplay *display = bh_mac_display(content, wanted);
        if (display == nil) {
            bh_common_set_error("requested display does not exist");
            return nil;
        }
        *pixels = bh_mac_display_pixels(display);
        return [[SCContentFilter alloc] initWithDisplay:display excludingWindows:@[]];
    }
    for (SCWindow *window in content.windows) {
        if (!bh_mac_window_matches(window, desc, identifier)) {
            continue;
        }
        SCContentFilter *filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:window];
        *pixels = CGSizeMake(window.frame.size.width * filter.pointPixelScale,
                             window.frame.size.height * filter.pointPixelScale);
        return filter;
    }
    bh_common_set_error("requested window does not exist");
    return nil;
}

enum {
    BH_MAC_CHANGE_PENDING = 0,
    BH_MAC_CHANGE_FINISHED = 1,
    BH_MAC_CHANGE_ABANDONED = 2
};

static bool bh_mac_change_capture(SCStream *stream, BOOL start) {
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block BOOL succeeded = NO;
    __block _Atomic int phase = BH_MAC_CHANGE_PENDING;
    void (^finished)(NSError *) = ^(NSError *error) {
        succeeded = error == nil;
        int expected = BH_MAC_CHANGE_PENDING;
        if (atomic_compare_exchange_strong(&phase, &expected, BH_MAC_CHANGE_FINISHED)) {
            dispatch_semaphore_signal(done);
        } else if (start && error == nil) {
            [stream stopCaptureWithCompletionHandler:nil];
        }
    };
    if (start) {
        [stream startCaptureWithCompletionHandler:finished];
    } else {
        [stream stopCaptureWithCompletionHandler:finished];
    }
    int expected = BH_MAC_CHANGE_PENDING;
    if (!bh_mac_wait_semaphore(done, BH_MAC_CAPTURE_TIMEOUT_SECONDS)
        && atomic_compare_exchange_strong(&phase, &expected, BH_MAC_CHANGE_ABANDONED)) {
        return false;
    }
    return succeeded;
}

bool bh_mac_capture_attach(BhMacSource *source, const BhSourceDesc *desc, NSString *identifier) {
    SCShareableContent *content = bh_mac_shareable_content();
    if (content == nil) {
        return false;
    }
    CGSize pixels = CGSizeZero;
    SCContentFilter *filter = bh_mac_filter(content, desc, identifier, &pixels);
    if (filter == nil) {
        return false;
    }
    SCStreamConfiguration *configuration = [[SCStreamConfiguration alloc] init];
    configuration.width = desc->w != 0u ? desc->w : (size_t)pixels.width;
    configuration.height = desc->h != 0u ? desc->h : (size_t)pixels.height;
    configuration.pixelFormat = kCVPixelFormatType_32BGRA;
    configuration.queueDepth = 3;
    configuration.colorSpaceName = kCGColorSpaceSRGB;
    configuration.showsCursor = (desc->flags & BH_MAC_SOURCE_HIDE_CURSOR) == 0u;
    if (desc->fps_num != 0u && desc->fps_den != 0u) {
        configuration.minimumFrameInterval = CMTimeMake(desc->fps_den, (int32_t)desc->fps_num);
    }

    BhMacScreenStream *screen = [[BhMacScreenStream alloc] init];
    screen->source = source;
    screen->sourceHandle = source->handle;
    screen->capturesDisplay = desc->kind == BH_SRC_DISPLAY;
    screen->repeats = [[BhMacRepeatFilter alloc] init];
    screen->frames = dispatch_queue_create("bloody.capture", DISPATCH_QUEUE_SERIAL);
    dispatch_async(screen->frames, ^{
        bh_mac_compare_start();
    });
    screen->stream = [[SCStream alloc] initWithFilter:filter configuration:configuration delegate:screen];
    NSError *error = nil;
    if (![screen->stream addStreamOutput:screen type:SCStreamOutputTypeScreen sampleHandlerQueue:screen->frames error:&error]
        || !bh_mac_change_capture(screen->stream, YES)) {
        bh_common_set_error("ScreenCaptureKit could not start the stream");
        return false;
    }
    return bh_mac_install_switch(source, dispatch_group_create(), nil, ^(BOOL active, void (^finished)(NSError *)) {
        [screen changeCapture:active finished:finished];
    });
}

BhMacStop bh_mac_capture_audio(uint64_t port, pid_t application, uint32_t rate, uint32_t channels, BhMacPcmSink sink) {
    if ((rate != 8000u && rate != 16000u && rate != 24000u && rate != 48000u) || channels == 0u
        || channels > BH_MAC_AUDIO_CHANNELS_MAX) {
        bh_common_set_error("system audio capture supports 8, 16, 24 or 48 kHz mono or stereo");
        return nil;
    }
    SCShareableContent *content = bh_mac_shareable_content();
    if (content == nil) {
        return nil;
    }
    NSArray<SCRunningApplication *> *applications =
        application != 0 ? bh_mac_applications(content, application, nil) : nil;
    if (applications != nil && applications.count == 0u) {
        bh_common_set_error("requested application is not running");
        return nil;
    }
    SCDisplay *display = bh_mac_application_display(content, applications);
    if (display == nil) {
        return nil;
    }
    SCContentFilter *filter = applications != nil
        ? [[SCContentFilter alloc] initWithDisplay:display includingApplications:applications exceptingWindows:@[]]
        : [[SCContentFilter alloc] initWithDisplay:display excludingWindows:@[]];
    SCStreamConfiguration *configuration = [[SCStreamConfiguration alloc] init];
    configuration.width = 2u;
    configuration.height = 2u;
    configuration.minimumFrameInterval = CMTimeMake(1, 1);
    configuration.capturesAudio = YES;
    configuration.excludesCurrentProcessAudio = YES;
    configuration.sampleRate = rate;
    configuration.channelCount = channels;

    BhMacScreenStream *audio = [[BhMacScreenStream alloc] init];
    audio->sourceHandle = port;
    audio->sink = sink;
    audio->channels = channels;
    audio->interleaved = [NSMutableData data];
    audio->frames = dispatch_queue_create("bloody.capture.audio", DISPATCH_QUEUE_SERIAL);
    audio->stream = [[SCStream alloc] initWithFilter:filter configuration:configuration delegate:audio];
    NSError *error = nil;
    if (![audio->stream addStreamOutput:audio type:SCStreamOutputTypeScreen sampleHandlerQueue:audio->frames error:&error]
        || ![audio->stream addStreamOutput:audio type:SCStreamOutputTypeAudio sampleHandlerQueue:audio->frames error:&error]
        || !bh_mac_change_capture(audio->stream, YES)) {
        bh_common_set_error("ScreenCaptureKit could not start the audio stream");
        return nil;
    }
    return ^{
        bh_mac_change_capture(audio->stream, NO);
    };
}

@interface BhMacCameraStream : NSObject <AVCaptureVideoDataOutputSampleBufferDelegate> {
@public
    __weak BhMacSource *source;
    AVCaptureSession *session;
    dispatch_queue_t frames;
}
@end

@implementation BhMacCameraStream
- (void)captureOutput:(AVCaptureOutput *)output
didOutputSampleBuffer:(CMSampleBufferRef)sample
       fromConnection:(AVCaptureConnection *)connection {
    @autoreleasepool {
        CVPixelBufferRef buffer = CMSampleBufferGetImageBuffer(sample);
        if (buffer == NULL) {
            return;
        }
        CMTime stamp = CMSampleBufferGetPresentationTimeStamp(sample);
        CMClockRef clock = session.synchronizationClock;
        if (clock != NULL) {
            stamp = CMSyncConvertTime(stamp, clock, CMClockGetHostTimeClock());
        }
        CMTime pts = CMTimeConvertScale(stamp, (int32_t)BH_MAC_NS_PER_SECOND, kCMTimeRoundingMethod_RoundHalfAwayFromZero);
        [source publishPixelBuffer:buffer ptsNs:(uint64_t)pts.value flags:BH_MAC_FRAME_PREMULTIPLIED];
    }
}
@end

static uint64_t bh_mac_stable_id(NSString *text) {
    uint64_t hash = 14695981039346656037ull;
    for (const char *byte = text.UTF8String; byte != NULL && *byte != '\0'; ++byte) {
        hash = (hash ^ (uint8_t)*byte) * 1099511628211ull;
    }
    return hash;
}

static NSArray<AVCaptureDevice *> *bh_mac_cameras(void) {
    NSMutableArray<AVCaptureDeviceType> *types =
        [NSMutableArray arrayWithObject:AVCaptureDeviceTypeBuiltInWideAngleCamera];
    if (@available(macOS 14.0, *)) {
        [types addObject:AVCaptureDeviceTypeExternal];
        [types addObject:AVCaptureDeviceTypeContinuityCamera];
        [types addObject:AVCaptureDeviceTypeDeskViewCamera];
    }
    return [AVCaptureDeviceDiscoverySession discoverySessionWithDeviceTypes:types
                                                                  mediaType:AVMediaTypeVideo
                                                                   position:AVCaptureDevicePositionUnspecified].devices;
}

uint64_t bh_mac_enum_cameras(BhDevice *out, size_t cap) {
    AVCaptureDevice *preferred = [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeVideo];
    uint64_t count = 0;
    for (AVCaptureDevice *camera in bh_mac_cameras()) {
        if (out != NULL && count < cap) {
            BhDevice *device = &out[count];
            memset(device, 0, sizeof(*device));
            device->id = bh_mac_stable_id(camera.uniqueID);
            device->kind = BH_SRC_CAMERA;
            device->flags = [camera.uniqueID isEqualToString:preferred.uniqueID] ? 1u : 0u;
            CMVideoDimensions size = CMVideoFormatDescriptionGetDimensions(camera.activeFormat.formatDescription);
            device->w = (uint32_t)size.width;
            device->h = (uint32_t)size.height;
            bh_mac_copy_text(device->name, sizeof(device->name), camera.localizedName);
            bh_mac_copy_text(device->uid, sizeof(device->uid), camera.uniqueID);
        }
        count += 1u;
    }
    return count;
}

static AVCaptureDevice *bh_mac_camera(const BhSourceDesc *desc, NSString *identifier) {
    if (identifier == nil && desc->device == 0u) {
        return [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeVideo];
    }
    for (AVCaptureDevice *camera in bh_mac_cameras()) {
        if (identifier != nil ? [camera.uniqueID isEqualToString:identifier]
                              : bh_mac_stable_id(camera.uniqueID) == desc->device) {
            return camera;
        }
    }
    return nil;
}

static void bh_mac_camera_frame_rate(AVCaptureDevice *camera, const BhSourceDesc *desc) {
    if (desc->fps_num == 0u || desc->fps_den == 0u) {
        return;
    }
    double rate = (double)desc->fps_num / desc->fps_den;
    CMTime duration = CMTimeMake(desc->fps_den, (int32_t)desc->fps_num);
    for (AVFrameRateRange *range in camera.activeFormat.videoSupportedFrameRateRanges) {
        if (rate >= range.minFrameRate && rate <= range.maxFrameRate && [camera lockForConfiguration:NULL]) {
            camera.activeVideoMaxFrameDuration = kCMTimeInvalid;
            camera.activeVideoMinFrameDuration = duration;
            camera.activeVideoMaxFrameDuration = duration;
            [camera unlockForConfiguration];
            return;
        }
    }
}

bool bh_mac_camera_attach(BhMacSource *source, const BhSourceDesc *desc, NSString *identifier) {
    if ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo] != AVAuthorizationStatusAuthorized) {
        bh_common_set_error("camera permission is not granted");
        bh_mac_push_event(BH_EV_PERMISSION, 0u, 0u, BH_MAC_PERMISSION_CAMERA, 0u);
        return false;
    }
    AVCaptureDevice *camera = bh_mac_camera(desc, identifier);
    AVCaptureDeviceInput *input = camera != nil ? [AVCaptureDeviceInput deviceInputWithDevice:camera error:NULL] : nil;
    if (input == nil) {
        bh_common_set_error("requested camera does not exist or cannot be opened");
        return false;
    }
    BhMacCameraStream *stream = [[BhMacCameraStream alloc] init];
    stream->source = source;
    stream->frames = dispatch_queue_create("bloody.camera", DISPATCH_QUEUE_SERIAL);
    stream->session = [[AVCaptureSession alloc] init];
    AVCaptureVideoDataOutput *output = [[AVCaptureVideoDataOutput alloc] init];
    NSMutableDictionary *settings = [NSMutableDictionary dictionaryWithDictionary:@{
        (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
        (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (__bridge NSString *)kCVPixelBufferMetalCompatibilityKey: @YES
    }];
    if (desc->w != 0u && desc->h != 0u) {
        settings[(__bridge NSString *)kCVPixelBufferWidthKey] = @(desc->w);
        settings[(__bridge NSString *)kCVPixelBufferHeightKey] = @(desc->h);
    }
    output.videoSettings = settings;
    output.alwaysDiscardsLateVideoFrames = YES;
    [output setSampleBufferDelegate:stream queue:stream->frames];
    if (![stream->session canAddInput:input] || ![stream->session canAddOutput:output]) {
        bh_common_set_error("AVFoundation cannot connect the camera");
        return false;
    }
    [stream->session addInput:input];
    [stream->session addOutput:output];
    bh_mac_camera_frame_rate(camera, desc);
    dispatch_group_t predecessor = bh_mac_stopping_camera(camera.uniqueID);
    if (predecessor == nil) {
        [stream->session startRunning];
        if (!stream->session.isRunning) {
            bh_common_set_error("AVFoundation could not start the camera");
            return false;
        }
    }
    return bh_mac_install_camera(source, camera.uniqueID, predecessor, ^(BOOL active, void (^finished)(NSError *)) {
        if (active) {
            [stream->session startRunning];
        } else {
            [stream->session stopRunning];
        }
        finished(stream->session.isRunning == active
                     ? nil
                     : [NSError errorWithDomain:AVFoundationErrorDomain code:AVErrorSessionNotRunning userInfo:nil]);
    });
}
