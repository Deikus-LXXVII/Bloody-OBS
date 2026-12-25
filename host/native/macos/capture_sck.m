#import <AVFoundation/AVFoundation.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#include <string.h>
#import "mac_internal.h"

#define BH_MAC_SOURCE_HIDE_CURSOR 1u
#define BH_MAC_CAPTURE_TIMEOUT_SECONDS 5.0
#define BH_MAC_AUDIO_CHANNELS_MAX 2u

@interface BhMacScreenStream : NSObject <SCStreamOutput, SCStreamDelegate> {
@public
    __weak BhMacSource *source;
    SCStream *stream;
    dispatch_queue_t frames;
    uint64_t sourceHandle;
    BhMacPcmSink sink;
    uint32_t channels;
    NSMutableData *interleaved;
}
@end

@implementation BhMacScreenStream
- (void)deliverAudio:(CMSampleBufferRef)sample {
    struct {
        AudioBufferList list;
        AudioBuffer overflow[BH_MAC_AUDIO_CHANNELS_MAX - 1u];
    } planes;
    CMBlockBufferRef block = NULL;
    if (CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sample, NULL, &planes.list, sizeof(planes), NULL, NULL,
            kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment, &block) != noErr) {
        return;
    }
    size_t sampleFrames = (size_t)CMSampleBufferGetNumSamples(sample);
    [interleaved setLength:sampleFrames * channels * sizeof(float)];
    float *mixed = interleaved.mutableBytes;
    uint32_t channel = 0u;
    for (UInt32 plane = 0; plane < planes.list.mNumberBuffers; ++plane) {
        const AudioBuffer *buffer = &planes.list.mBuffers[plane];
        const float *samples = buffer->mData;
        for (UInt32 lane = 0; lane < buffer->mNumberChannels && channel < channels; ++lane, ++channel) {
            for (size_t frame = 0; frame < sampleFrames; ++frame) {
                mixed[frame * channels + channel] = samples[frame * buffer->mNumberChannels + lane];
            }
        }
    }
    CMTime pts = CMTimeConvertScale(CMSampleBufferGetPresentationTimeStamp(sample), (int32_t)BH_MAC_NS_PER_SECOND,
                                    kCMTimeRoundingMethod_RoundHalfAwayFromZero);
    if (channel == channels && sampleFrames > 0u) {
        sink(mixed, sampleFrames, (uint64_t)pts.value);
    }
    CFRelease(block);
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
        CMTime pts = CMTimeConvertScale(CMSampleBufferGetPresentationTimeStamp(sample), (int32_t)BH_MAC_NS_PER_SECOND,
                                        kCMTimeRoundingMethod_RoundHalfAwayFromZero);
        [source publishPixelBuffer:buffer ptsNs:(uint64_t)pts.value flags:BH_MAC_FRAME_PREMULTIPLIED];
    }
}

- (void)stream:(SCStream *)capture didStopWithError:(NSError *)error {
    bh_mac_push_event(BH_EV_SOURCE_STATE, (uint32_t)error.code, sourceHandle, 0u, 0u);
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

uint64_t bh_mac_enum_apps(BhDevice *out, size_t cap) {
    SCShareableContent *content = bh_mac_shareable_content();
    uint64_t count = 0;
    for (SCRunningApplication *application in content.applications) {
        if (application.applicationName.length == 0 || !bh_mac_owns_normal_window(content, application)) {
            continue;
        }
        if (out != NULL && count < cap) {
            BhDevice *device = &out[count];
            memset(device, 0, sizeof(*device));
            device->id = (uint64_t)application.processID;
            device->kind = BH_SRC_APP;
            bh_mac_copy_text(device->name, sizeof(device->name), application.applicationName);
            bh_mac_copy_text(device->uid, sizeof(device->uid), application.bundleIdentifier);
        }
        count += 1u;
    }
    return count;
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

static SCContentFilter *bh_mac_filter(SCShareableContent *content, const BhSourceDesc *desc, NSString *identifier, CGSize *pixels) {
    if (desc->kind == BH_SRC_APP) {
        NSArray<SCRunningApplication *> *applications = bh_mac_applications(content, (pid_t)desc->device, identifier);
        SCDisplay *display = bh_mac_display(content, CGMainDisplayID());
        if (applications.count == 0u || display == nil) {
            return nil;
        }
        *pixels = bh_mac_display_pixels(display);
        return [[SCContentFilter alloc] initWithDisplay:display includingApplications:applications exceptingWindows:@[]];
    }
    if (desc->kind == BH_SRC_DISPLAY) {
        CGDirectDisplayID wanted = desc->device != 0u ? (CGDirectDisplayID)desc->device : CGMainDisplayID();
        SCDisplay *display = bh_mac_display(content, wanted);
        if (display == nil) {
            return nil;
        }
        *pixels = bh_mac_display_pixels(display);
        return [[SCContentFilter alloc] initWithDisplay:display excludingWindows:@[]];
    }
    for (SCWindow *window in content.windows) {
        if (window.windowID != (CGWindowID)desc->device) {
            continue;
        }
        SCContentFilter *filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:window];
        *pixels = CGSizeMake(window.frame.size.width * filter.pointPixelScale,
                             window.frame.size.height * filter.pointPixelScale);
        return filter;
    }
    return nil;
}

static bool bh_mac_change_capture(SCStream *stream, BOOL start) {
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block BOOL succeeded = NO;
    void (^finished)(NSError *) = ^(NSError *error) {
        succeeded = error == nil;
        dispatch_semaphore_signal(done);
    };
    if (start) {
        [stream startCaptureWithCompletionHandler:finished];
    } else {
        [stream stopCaptureWithCompletionHandler:finished];
    }
    return bh_mac_wait_semaphore(done, BH_MAC_CAPTURE_TIMEOUT_SECONDS) && succeeded;
}

bool bh_mac_capture_attach(BhMacSource *source, const BhSourceDesc *desc, NSString *identifier) {
    SCShareableContent *content = bh_mac_shareable_content();
    if (content == nil) {
        return false;
    }
    CGSize pixels = CGSizeZero;
    SCContentFilter *filter = bh_mac_filter(content, desc, identifier, &pixels);
    if (filter == nil) {
        bh_common_set_error("requested display, window or application does not exist");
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
    screen->frames = dispatch_queue_create("bloody.capture", DISPATCH_QUEUE_SERIAL);
    screen->stream = [[SCStream alloc] initWithFilter:filter configuration:configuration delegate:screen];
    NSError *error = nil;
    if (![screen->stream addStreamOutput:screen type:SCStreamOutputTypeScreen sampleHandlerQueue:screen->frames error:&error]
        || !bh_mac_change_capture(screen->stream, YES)) {
        bh_common_set_error("ScreenCaptureKit could not start the stream");
        return false;
    }
    bh_mac_activity_retain();
    __block BOOL running = YES;
    source->activeHandler = ^(BOOL active) {
        if (active != running && bh_mac_change_capture(screen->stream, active)) {
            running = active;
        }
    };
    source->closeHandler = ^{
        if (running) {
            bh_mac_change_capture(screen->stream, NO);
            running = NO;
        }
        bh_mac_activity_release();
    };
    return true;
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
    SCDisplay *display = bh_mac_display(content, CGMainDisplayID());
    NSArray<SCRunningApplication *> *applications =
        application != 0 ? bh_mac_applications(content, application, nil) : nil;
    if (display == nil || (applications != nil && applications.count == 0u)) {
        bh_common_set_error("requested application is not running");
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
    for (AVFrameRateRange *range in camera.activeFormat.videoSupportedFrameRateRanges) {
        if (rate >= range.minFrameRate && rate <= range.maxFrameRate && [camera lockForConfiguration:NULL]) {
            camera.activeVideoMinFrameDuration = CMTimeMake(desc->fps_den, (int32_t)desc->fps_num);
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
    [stream->session startRunning];
    if (!stream->session.isRunning) {
        bh_common_set_error("AVFoundation could not start the camera");
        return false;
    }
    bh_mac_activity_retain();
    source->activeHandler = ^(BOOL active) {
        if (active && !stream->session.isRunning) {
            [stream->session startRunning];
        } else if (!active && stream->session.isRunning) {
            [stream->session stopRunning];
        }
    };
    source->closeHandler = ^{
        [stream->session stopRunning];
        bh_mac_activity_release();
    };
    return true;
}
