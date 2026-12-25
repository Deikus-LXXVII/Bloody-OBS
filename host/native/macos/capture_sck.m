#import <ScreenCaptureKit/ScreenCaptureKit.h>
#include <string.h>
#import "mac_internal.h"

#define BH_MAC_SOURCE_HIDE_CURSOR 1u
#define BH_MAC_CAPTURE_TIMEOUT_SECONDS 5.0

@interface BhMacScreenStream : NSObject <SCStreamOutput, SCStreamDelegate> {
@public
    __weak BhMacSource *source;
    SCStream *stream;
    dispatch_queue_t frames;
    uint64_t sourceHandle;
}
@end

@implementation BhMacScreenStream
- (void)stream:(SCStream *)capture didOutputSampleBuffer:(CMSampleBufferRef)sample ofType:(SCStreamOutputType)type {
    if (type != SCStreamOutputTypeScreen) {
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

static SCContentFilter *bh_mac_filter(SCShareableContent *content, const BhSourceDesc *desc, CGSize *pixels) {
    if (desc->kind == BH_SRC_DISPLAY) {
        CGDirectDisplayID wanted = desc->device != 0u ? (CGDirectDisplayID)desc->device : CGMainDisplayID();
        for (SCDisplay *display in content.displays) {
            if (display.displayID != wanted) {
                continue;
            }
            CGDisplayModeRef mode = CGDisplayCopyDisplayMode(wanted);
            *pixels = mode != NULL ? CGSizeMake(CGDisplayModeGetPixelWidth(mode), CGDisplayModeGetPixelHeight(mode))
                                   : CGSizeMake(display.width, display.height);
            CGDisplayModeRelease(mode);
            return [[SCContentFilter alloc] initWithDisplay:display excludingWindows:@[]];
        }
        return nil;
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

bool bh_mac_capture_attach(BhMacSource *source, const BhSourceDesc *desc) {
    SCShareableContent *content = bh_mac_shareable_content();
    if (content == nil) {
        return false;
    }
    CGSize pixels = CGSizeZero;
    SCContentFilter *filter = bh_mac_filter(content, desc, &pixels);
    if (filter == nil) {
        bh_common_set_error("requested display or window does not exist");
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
