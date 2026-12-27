#import <AVFoundation/AVFoundation.h>
#import <VideoToolbox/VideoToolbox.h>
#include <pthread.h>
#include <stdatomic.h>
#include <os/lock.h>
#include <string.h>
#import "mac_internal.h"

#define BH_MAC_MEDIA_AUDIO_RATE 48000u
#define BH_MAC_MEDIA_AUDIO_CHANNELS 2u
#define BH_MAC_MEDIA_AUDIO_READ_AHEAD_NS 500000000ull
#define BH_MAC_MEDIA_AUDIO_MIN_READ_AHEAD_NS 100000000ull
#define BH_MAC_MEDIA_PICTURES_AHEAD 3u
#define BH_MAC_MEDIA_LONGEST_SLEEP_NS 1000000000ull
#define BH_MAC_MEDIA_LOAD_TIMEOUT_SECONDS 10.0
#define BH_MAC_MEDIA_MIN_SPEED 0.1
#define BH_MAC_MEDIA_MAX_SPEED 8.0
#define BH_MAC_MEDIA_HD_HEIGHT 720
#define BH_MAC_MEDIA_MAX_SEEK_MS ((double)(INT64_MAX / 1000000ll))
#define BH_MAC_MEDIA_ENDED 1u

@interface BhMacMediaFile : NSObject {
@public
    AVURLAsset *asset;
    AVURLAsset *soundAsset;
    AVAssetTrack *video;
    NSArray<AVAssetTrack *> *audio;
    BOOL wantsBgra;
    BOOL hasAlpha;
    BOOL hasDirectPictures;
    CMTimeMapping shown;
}
@end

@implementation BhMacMediaFile
@end

static NSArray<AVAssetTrack *> *bh_mac_media_tracks(AVURLAsset *asset, AVMediaType type) {
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block NSArray<AVAssetTrack *> *found = nil;
    [asset loadTracksWithMediaType:type completionHandler:^(NSArray<AVAssetTrack *> *tracks, NSError *error) {
        found = error == nil ? tracks : nil;
        dispatch_semaphore_signal(done);
    }];
    return bh_mac_wait_semaphore(done, BH_MAC_MEDIA_LOAD_TIMEOUT_SECONDS) ? found : nil;
}

static void bh_mac_media_inspect_edits(BhMacMediaFile *file) {
    AVAssetTrackSegment *only = nil;
    for (AVAssetTrackSegment *segment in file->video.segments) {
        if (segment.empty) {
            continue;
        }
        if (only != nil) {
            return;
        }
        only = segment;
    }
    if (only == nil || CMTimeCompare(only.timeMapping.source.duration, only.timeMapping.target.duration) != 0) {
        return;
    }
    file->shown = only.timeMapping;
    file->hasDirectPictures = file->video.canProvideSampleCursors;
}

static void bh_mac_media_inspect_format(BhMacMediaFile *file) {
    AVAssetTrack *track = file->video;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [track loadValuesAsynchronouslyForKeys:@[@"formatDescriptions", @"segments", @"canProvideSampleCursors"]
                           completionHandler:^{
        dispatch_semaphore_signal(done);
    }];
    file->wantsBgra = YES;
    if (!bh_mac_wait_semaphore(done, BH_MAC_MEDIA_LOAD_TIMEOUT_SECONDS)) {
        return;
    }
    bh_mac_media_inspect_edits(file);
    CMFormatDescriptionRef format = (__bridge CMFormatDescriptionRef)track.formatDescriptions.firstObject;
    if (format == NULL) {
        return;
    }
    CFTypeRef alpha = CMFormatDescriptionGetExtension(format, kCMFormatDescriptionExtension_ContainsAlphaChannel);
    FourCharCode codec = CMFormatDescriptionGetMediaSubType(format);
    CFTypeRef depth = CMFormatDescriptionGetExtension(format, kCMFormatDescriptionExtension_Depth);
    bool deep_prores = codec == kCMVideoCodecType_AppleProRes4444 || codec == kCMVideoCodecType_AppleProRes4444XQ;
    bool declares_alpha = alpha != NULL && CFGetTypeID(alpha) == CFBooleanGetTypeID()
        && CFBooleanGetValue((CFBooleanRef)alpha);
    bool full_depth = depth != NULL && CFGetTypeID(depth) == CFNumberGetTypeID()
        && [(__bridge NSNumber *)depth intValue] == 32;
    file->hasAlpha = declares_alpha || (deep_prores && full_depth);
    if (file->hasAlpha) {
        return;
    }
    CFTypeRef matrix = CMFormatDescriptionGetExtension(format, kCMFormatDescriptionExtension_YCbCrMatrix);
    file->wantsBgra = matrix != NULL ? !CFEqual(matrix, kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2)
                                     : CMVideoFormatDescriptionGetDimensions(format).height < BH_MAC_MEDIA_HD_HEIGHT;
}

static uint32_t bh_mac_media_frame_flags(CVPixelBufferRef buffer, bool has_alpha) {
    if (!has_alpha) {
        return BH_MAC_FRAME_PREMULTIPLIED;
    }
    CFTypeRef mode = CVBufferCopyAttachment(buffer, kCVImageBufferAlphaChannelModeKey, NULL);
    bool premultiplied = mode != NULL && CFEqual(mode, kCVImageBufferAlphaChannelMode_PremultipliedAlpha);
    if (mode != NULL) {
        CFRelease(mode);
    }
    return premultiplied ? BH_MAC_FRAME_PREMULTIPLIED : 0u;
}

static BhMacMediaFile *bh_mac_media_load(NSDictionary<NSString *, NSString *> *settings) {
    NSString *path = bh_mac_setting_path(settings, @"path");
    if (path == nil || ![NSFileManager.defaultManager isReadableFileAtPath:path]) {
        bh_common_set_error("media source needs path= naming a readable local file");
        return nil;
    }
    BhMacMediaFile *file = [[BhMacMediaFile alloc] init];
    file->asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:nil];
    file->video = bh_mac_media_tracks(file->asset, AVMediaTypeVideo).firstObject;
    file->soundAsset = [AVURLAsset URLAssetWithURL:file->asset.URL options:nil];
    file->audio = bh_mac_media_tracks(file->soundAsset, AVMediaTypeAudio);
    if (file->video == nil && file->audio.count == 0u) {
        bh_common_set_error("media file has no decodable video or audio track");
        return nil;
    }
    if (file->video != nil) {
        bh_mac_media_inspect_format(file);
    }
    return file;
}

static uint64_t bh_mac_media_time_ns(CMTime time) {
    if (!CMTIME_IS_NUMERIC(time)) {
        return 0u;
    }
    int64_t value = CMTimeConvertScale(time, (int32_t)BH_MAC_NS_PER_SECOND, kCMTimeRoundingMethod_RoundHalfAwayFromZero).value;
    return value > 0 ? (uint64_t)value : 0u;
}

@protocol BhMacSampleOutput <NSObject>
- (CMSampleBufferRef)copyNextSampleBuffer CF_RETURNS_RETAINED;
@end

@interface AVAssetReaderOutput (BhMacSampleOutput) <BhMacSampleOutput>
@end

@interface BhMacDirectPictures : NSObject <BhMacSampleOutput> {
@public
    AVSampleBufferGenerator *generator;
    AVSampleCursor *decodeCursor;
    AVSampleCursor *shownCursor;
    NSDictionary *pixelSettings;
    NSMutableDictionary<NSValue *, id> *decoded;
    VTDecompressionSessionRef session;
    CMTimeMapping shown;
    CMTime from;
    CMTime decodeStart;
    uint64_t sessionNumber;
    os_unfair_lock lock;
    NSError *error;
    NSError *missingReference;
    _Atomic bool stopped;
    BOOL decodedAll;
    BOOL shownAll;
    BOOL shownAny;
    BOOL retried;
}
@end

static NSError *bh_mac_media_status_error(OSStatus status) {
    return [NSError errorWithDomain:NSOSStatusErrorDomain code:status userInfo:nil];
}

static AVSampleCursor *bh_mac_media_refresh_cursor(AVSampleCursor *shownCursor) {
    AVSampleCursor *cursor = [shownCursor copy];
    CMTime firstShown = shownCursor.presentationTimeStamp;
    while (cursor != nil && (!cursor.currentSampleSyncInfo.sampleIsFullSync
        || CMTimeCompare(cursor.presentationTimeStamp, firstShown) > 0)) {
        if ([cursor stepInDecodeOrderByCount:-1] != -1) {
            break;
        }
    }
    return cursor;
}

@implementation BhMacDirectPictures
- (BOOL)acceptFormat:(CMFormatDescriptionRef)format atSync:(BOOL)isSync {
    if (session != NULL && VTDecompressionSessionCanAcceptFormatDescription(session, format)) {
        return YES;
    }
    if (session != NULL && !isSync) {
        [self failWithError:bh_mac_media_status_error(kVTInvalidSessionErr)];
        return NO;
    }
    [self closeSession];
    OSStatus result = VTDecompressionSessionCreate(NULL, format, NULL, (__bridge CFDictionaryRef)pixelSettings, NULL, &session);
    if (result != noErr) {
        [self failWithError:bh_mac_media_status_error(result)];
        return NO;
    }
    VTSessionSetProperty(session, kVTDecompressionPropertyKey_RealTime, kCFBooleanTrue);
    return YES;
}

- (void)closeSession {
    if (session == NULL) {
        return;
    }
    VTDecompressionSessionWaitForAsynchronousFrames(session);
    VTDecompressionSessionInvalidate(session);
    CFRelease(session);
    session = NULL;
    os_unfair_lock_lock(&lock);
    sessionNumber += 1u;
    os_unfair_lock_unlock(&lock);
}

- (void)failWithError:(NSError *)failure {
    os_unfair_lock_lock(&lock);
    error = error ?: failure;
    os_unfair_lock_unlock(&lock);
}

- (void)takePicture:(CVImageBufferRef)picture at:(CMTime)time status:(OSStatus)status fromSession:(uint64_t)number {
    BOOL mayMissReference = CMTimeCompare(time, decodeStart) < 0;
    os_unfair_lock_lock(&lock);
    if (number != sessionNumber) {
        os_unfair_lock_unlock(&lock);
        return;
    }
    if (picture != NULL) {
        decoded[[NSValue valueWithCMTime:time]] = (__bridge id)picture;
    } else if (status == kVTVideoDecoderReferenceMissingErr && mayMissReference) {
        missingReference = missingReference ?: bh_mac_media_status_error(status);
    } else if (status != noErr) {
        error = error ?: bh_mac_media_status_error(status);
    }
    os_unfair_lock_unlock(&lock);
}

- (NSError *)failure {
    os_unfair_lock_lock(&lock);
    NSError *current = error;
    os_unfair_lock_unlock(&lock);
    return current;
}

- (void)decodeSample {
    NSError *refusal = nil;
    AVSampleBufferRequest *request = [[AVSampleBufferRequest alloc] initWithStartCursor:decodeCursor];
    CMSampleBufferRef sample = [generator createSampleBufferForRequest:request error:&refusal];
    CMTime time = decodeCursor.presentationTimeStamp;
    BOOL isSeen = CMTimeCompare(time, shownCursor.presentationTimeStamp) >= 0;
    BOOL isNeeded = isSeen || CMTimeCompare(time, decodeStart) >= 0;
    BOOL isSync = decodeCursor.currentSampleSyncInfo.sampleIsFullSync;
    decodedAll = [decodeCursor stepInDecodeOrderByCount:1] != 1;
    if (sample == NULL) {
        [self failWithError:refusal ?: bh_mac_media_status_error(kCMSampleBufferError_DataFailed)];
        return;
    }
    CMFormatDescriptionRef format = CMSampleBufferGetFormatDescription(sample);
    if (CMSampleBufferGetNumSamples(sample) > 0 && format != NULL && isNeeded && !atomic_load(&stopped)
        && [self acceptFormat:format atSync:isSync]) {
        uint64_t number = sessionNumber;
        VTDecodeFrameFlags flags = kVTDecodeFrame_EnableAsynchronousDecompression
            | (isSeen ? 0u : (VTDecodeFrameFlags)kVTDecodeFrame_DoNotOutputFrame);
        OSStatus submitted = VTDecompressionSessionDecodeFrameWithOutputHandler(session, sample, flags, NULL,
            ^(OSStatus result, VTDecodeInfoFlags info, CVImageBufferRef picture, CMTime pts, CMTime duration) {
                (void)info;
                (void)pts;
                (void)duration;
                [self takePicture:isSeen ? picture : NULL at:time status:result fromSession:number];
            });
        if (submitted != noErr) {
            [self takePicture:NULL at:time status:submitted fromSession:number];
        }
    }
    CFRelease(sample);
}

- (CMSampleBufferRef)copySampleOf:(CVPixelBufferRef)picture from:(CMTime)start to:(CMTime)end CF_RETURNS_RETAINED {
    CMTime offset = CMTimeSubtract(shown.target.start, shown.source.start);
    CMSampleTimingInfo timing = {
        .duration = CMTimeSubtract(end, start),
        .presentationTimeStamp = CMTimeAdd(start, offset),
        .decodeTimeStamp = kCMTimeInvalid
    };
    CMVideoFormatDescriptionRef format = NULL;
    CMSampleBufferRef sample = NULL;
    OSStatus result = CMVideoFormatDescriptionCreateForImageBuffer(NULL, picture, &format);
    if (result == noErr) {
        result = CMSampleBufferCreateReadyWithImageBuffer(NULL, picture, format, &timing, &sample);
        CFRelease(format);
    }
    if (result != noErr) {
        [self failWithError:bh_mac_media_status_error(result)];
    }
    return sample;
}

- (void)decodeShownPicture {
    while (!decodedAll && !atomic_load(&stopped) && [self failure] == nil
        && [decodeCursor comparePositionInDecodeOrderWithPositionOfCursor:shownCursor] != NSOrderedDescending) {
        [self decodeSample];
    }
    if (session != NULL) {
        VTDecompressionSessionWaitForAsynchronousFrames(session);
    }
}

- (void)startDecodeCursor {
    decodeCursor = bh_mac_media_refresh_cursor(shownCursor);
    decodeStart = decodeCursor.presentationTimeStamp;
    decodedAll = NO;
}

- (void)restartDecoder {
    [self closeSession];
    os_unfair_lock_lock(&lock);
    [decoded removeAllObjects];
    error = nil;
    os_unfair_lock_unlock(&lock);
    [self startDecodeCursor];
}

- (CMSampleBufferRef)copyShownPicture CF_RETURNS_RETAINED {
    CMTime shownEnd = CMTimeRangeGetEnd(shown.source);
    CMTime start = shownCursor.presentationTimeStamp;
    AVSampleCursor *following = [shownCursor copy];
    BOOL isLast = [following stepInPresentationOrderByCount:1] != 1;
    CMTime end = isLast ? CMTimeAdd(start, shownCursor.currentSampleDuration) : following.presentationTimeStamp;
    end = CMTIME_IS_NUMERIC(end) ? CMTimeMinimum(end, shownEnd) : shownEnd;
    NSValue *key = [NSValue valueWithCMTime:start];
    os_unfair_lock_lock(&lock);
    id picture = decoded[key];
    [decoded removeObjectForKey:key];
    os_unfair_lock_unlock(&lock);
    start = CMTimeMaximum(start, from);
    CMSampleBufferRef sample = NULL;
    if (picture != nil && bh_mac_media_time_ns(CMTimeSubtract(end, start)) > 0u) {
        sample = [self copySampleOf:(__bridge CVPixelBufferRef)picture from:start to:end];
        if (sample == NULL) {
            return NULL;
        }
    }
    shownCursor = following;
    shownAll = isLast || CMTimeCompare(end, shownEnd) >= 0;
    return sample;
}

- (CMSampleBufferRef)copyNextSampleBuffer {
    while (!shownAll && !atomic_load(&stopped)) {
        [self decodeShownPicture];
        if (atomic_load(&stopped)) {
            return NULL;
        }
        if ([self failure] != nil) {
            if (retried) {
                return NULL;
            }
            retried = YES;
            [self restartDecoder];
            continue;
        }
        CMSampleBufferRef sample = [self copyShownPicture];
        if (sample != NULL) {
            shownAny = YES;
            retried = NO;
            return sample;
        }
        if ([self failure] != nil) {
            return NULL;
        }
    }
    if (!shownAny && missingReference != nil) {
        [self failWithError:missingReference];
    }
    return NULL;
}

- (uint64_t)resumeNs {
    CMTime start = shownAny ? CMTimeMaximum(shownCursor.presentationTimeStamp, from) : from;
    CMTime shownStart = CMTimeAdd(start, CMTimeSubtract(shown.target.start, shown.source.start));
    CMTime rounded = CMTimeConvertScale(shownStart, (int32_t)BH_MAC_NS_PER_SECOND, kCMTimeRoundingMethod_RoundTowardPositiveInfinity);
    return rounded.value > 0 ? (uint64_t)rounded.value : 0u;
}

- (void)stop {
    atomic_store(&stopped, true);
    os_unfair_lock_lock(&lock);
    NSMutableDictionary *waiting = decoded;
    decoded = nil;
    os_unfair_lock_unlock(&lock);
    [waiting removeAllObjects];
}

- (void)dealloc {
    [self closeSession];
}
@end

static BhMacDirectPictures *bh_mac_media_direct_pictures(BhMacMediaFile *file, NSDictionary *pixelSettings, uint64_t from_ns) {
    if (!file->hasDirectPictures) {
        return nil;
    }
    CMTime offset = CMTimeSubtract(file->shown.source.start, file->shown.target.start);
    CMTime from = CMTimeAdd(CMTimeMake((int64_t)from_ns, (int32_t)BH_MAC_NS_PER_SECOND), offset);
    if (CMTimeCompare(from, file->shown.source.start) < 0) {
        return nil;
    }
    BhMacDirectPictures *pictures = [[BhMacDirectPictures alloc] init];
    pictures->lock = OS_UNFAIR_LOCK_INIT;
    pictures->shown = file->shown;
    pictures->from = from;
    pictures->shownAll = CMTimeCompare(from, CMTimeRangeGetEnd(file->shown.source)) >= 0;
    if (pictures->shownAll) {
        return pictures;
    }
    pictures->pixelSettings = pixelSettings;
    pictures->decoded = [NSMutableDictionary dictionary];
    pictures->generator = [[AVSampleBufferGenerator alloc] initWithAsset:file->asset timebase:NULL];
    pictures->shownCursor = [file->video makeSampleCursorWithPresentationTimeStamp:from];
    [pictures startDecodeCursor];
    if (pictures->decodeCursor == nil) {
        return nil;
    }
    CMFormatDescriptionRef format = [pictures->decodeCursor copyCurrentSampleFormatDescription];
    BOOL decodable = format != NULL && [pictures acceptFormat:format atSync:YES];
    if (format != NULL) {
        CFRelease(format);
    }
    return decodable ? pictures : nil;
}

@interface BhMacTrackReader : NSObject {
@public
    AVAssetReader *reader;
    BhMacMediaFile *file;
    BhMacDirectPictures *pictures;
    NSError *refusal;
    id<BhMacSampleOutput> output;
    NSMutableArray *samples;
    dispatch_block_t arrived;
    NSUInteger capacity;
    os_unfair_lock lock;
    BOOL finished;
    BOOL filling;
    BOOL stopped;
}
@end

static NSDictionary *bh_mac_media_pixel_settings(BhMacMediaFile *file) {
    OSType format = file->wantsBgra ? kCVPixelFormatType_32BGRA : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    return @{
        (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(format),
        (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (__bridge NSString *)kCVPixelBufferMetalCompatibilityKey: @YES
    };
}

static BOOL bh_mac_media_open_system_reader(BhMacTrackReader *track, AVAsset *asset, AVAssetReaderOutput *output, uint64_t from_ns) {
    NSError *error = nil;
    AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:asset error:&error];
    if (reader == nil || ![reader canAddOutput:output]) {
        return NO;
    }
    output.alwaysCopiesSampleData = NO;
    reader.timeRange = CMTimeRangeMake(CMTimeMake((int64_t)from_ns, (int32_t)BH_MAC_NS_PER_SECOND), kCMTimePositiveInfinity);
    [reader addOutput:output];
    if (![reader startReading]) {
        return NO;
    }
    track->reader = reader;
    track->output = output;
    return YES;
}

static BOOL bh_mac_media_open_system_pictures(BhMacTrackReader *track, uint64_t from_ns) {
    AVAssetReaderTrackOutput *output =
        [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:track->file->video
                                                   outputSettings:bh_mac_media_pixel_settings(track->file)];
    return bh_mac_media_open_system_reader(track, track->file->asset, output, from_ns);
}

@implementation BhMacTrackReader
- (BOOL)replaceRefusedPictures {
    NSError *failure = [pictures failure];
    if (failure == nil) {
        return NO;
    }
    uint64_t resumeNs = [pictures resumeNs];
    refusal = failure;
    output = nil;
    [pictures closeSession];
    os_unfair_lock_lock(&lock);
    pictures = nil;
    BOOL wanted = !stopped;
    os_unfair_lock_unlock(&lock);
    return wanted && bh_mac_media_open_system_pictures(self, resumeNs);
}

- (CMSampleBufferRef)copySample CF_RETURNS_RETAINED {
    CMSampleBufferRef sample = [output copyNextSampleBuffer];
    if (sample == NULL && [self replaceRefusedPictures]) {
        sample = [output copyNextSampleBuffer];
    }
    if (sample != NULL) {
        refusal = nil;
    }
    return sample;
}

- (BOOL)readSample {
    CMSampleBufferRef sample = [self copySample];
    os_unfair_lock_lock(&lock);
    if (sample == NULL) {
        finished = YES;
    } else if (!stopped && CMSampleBufferGetNumSamples(sample) > 0) {
        [samples addObject:(__bridge id)sample];
    }
    filling = !finished && !stopped && samples.count < capacity;
    BOOL wantsMore = filling;
    BOOL wanted = !stopped;
    os_unfair_lock_unlock(&lock);
    if (sample != NULL) {
        CFRelease(sample);
    }
    if (wanted) {
        arrived();
    }
    return wantsMore;
}

- (void)fill {
    os_unfair_lock_lock(&lock);
    BOOL starts = !filling && !finished && !stopped && samples.count <= capacity / 2u;
    filling = filling || starts;
    os_unfair_lock_unlock(&lock);
    if (!starts) {
        return;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        BOOL wantsMore = YES;
        while (wantsMore) {
            @autoreleasepool {
                wantsMore = [self readSample];
            }
        }
    });
}

- (CMSampleBufferRef)next {
    os_unfair_lock_lock(&lock);
    CMSampleBufferRef sample = (__bridge CMSampleBufferRef)samples.firstObject;
    os_unfair_lock_unlock(&lock);
    return sample;
}

- (void)dropSample {
    os_unfair_lock_lock(&lock);
    id dropped = samples.firstObject;
    if (dropped != nil) {
        [samples removeObjectAtIndex:0u];
    }
    os_unfair_lock_unlock(&lock);
    [self fill];
}

- (BOOL)isFilled {
    os_unfair_lock_lock(&lock);
    BOOL filled = finished || samples.count >= capacity;
    os_unfair_lock_unlock(&lock);
    return filled;
}

- (BOOL)isExhausted {
    os_unfair_lock_lock(&lock);
    BOOL exhausted = finished && samples.count == 0u;
    os_unfair_lock_unlock(&lock);
    return exhausted;
}

- (void)stop {
    os_unfair_lock_lock(&lock);
    stopped = YES;
    BhMacDirectPictures *reading = pictures;
    NSMutableArray *queued = samples;
    samples = nil;
    os_unfair_lock_unlock(&lock);
    [reading stop];
    [queued removeAllObjects];
}

- (NSError *)failure {
    return reader.error ?: refusal;
}

- (void)dealloc {
    [reader cancelReading];
}
@end

static BhMacTrackReader *bh_mac_media_track_reader(NSUInteger capacity) {
    BhMacTrackReader *track = [[BhMacTrackReader alloc] init];
    track->samples = [NSMutableArray array];
    track->capacity = capacity;
    track->lock = OS_UNFAIR_LOCK_INIT;
    return track;
}

static BhMacTrackReader *bh_mac_media_video_reader(BhMacMediaFile *file, uint64_t from_ns) {
    if (file->video == nil) {
        return nil;
    }
    BhMacTrackReader *track = bh_mac_media_track_reader(BH_MAC_MEDIA_PICTURES_AHEAD);
    track->file = file;
    track->pictures = bh_mac_media_direct_pictures(file, bh_mac_media_pixel_settings(file), from_ns);
    track->output = track->pictures;
    return track->pictures != nil || bh_mac_media_open_system_pictures(track, from_ns) ? track : nil;
}

static BhMacTrackReader *bh_mac_media_audio_reader(BhMacMediaFile *file, uint64_t from_ns) {
    if (file->audio.count == 0u) {
        return nil;
    }
    NSDictionary *settings = @{
        AVFormatIDKey: @(kAudioFormatLinearPCM),
        AVSampleRateKey: @(BH_MAC_MEDIA_AUDIO_RATE),
        AVNumberOfChannelsKey: @(BH_MAC_MEDIA_AUDIO_CHANNELS),
        AVLinearPCMBitDepthKey: @32,
        AVLinearPCMIsFloatKey: @YES,
        AVLinearPCMIsNonInterleaved: @NO,
        AVLinearPCMIsBigEndianKey: @NO
    };
    AVAssetReaderAudioMixOutput *output =
        [AVAssetReaderAudioMixOutput assetReaderAudioMixOutputWithAudioTracks:file->audio audioSettings:settings];
    BhMacTrackReader *track = bh_mac_media_track_reader(1u);
    return bh_mac_media_open_system_reader(track, file->soundAsset, output, from_ns) ? track : nil;
}

@interface BhMacPlayer : NSObject {
@public
    __weak BhMacSource *source;
    uint64_t sourceHandle;
    pthread_mutex_t lock;
    pthread_cond_t changed;
    dispatch_semaphore_t exited;
    BhMacMediaFile *requestedFile;
    double requestedSpeed;
    uint64_t requestedSeekNs;
    uint64_t audioPort;
    BOOL seekRequested;
    BOOL looping;
    BOOL paused;
    BOOL active;
    BOOL ended;
    BOOL closed;
    BhMacMediaFile *_file;
    BhMacTrackReader *_video;
    BhMacTrackReader *_audio;
    uint64_t _anchorHostNs;
    uint64_t _anchorMediaNs;
    uint64_t _readFromNs;
    uint64_t _mediaEndNs;
    uint64_t _passStartNs;
    double _speed;
    BOOL _running;
    BOOL _needsPoster;
    BOOL _delivered;
    BOOL _soundFinished;
    uint64_t arrivals;
    uint64_t _seenArrivals;
}
@end

@implementation BhMacPlayer
- (instancetype)init {
    self = [super init];
    if (self != nil) {
        pthread_mutex_init(&lock, NULL);
        pthread_cond_init(&changed, NULL);
        exited = dispatch_semaphore_create(0);
    }
    return self;
}

- (void)dealloc {
    pthread_cond_destroy(&changed);
    pthread_mutex_destroy(&lock);
}

- (uint64_t)positionAt:(uint64_t)now {
    if (!_running || _needsPoster || now <= _anchorHostNs) {
        return _anchorMediaNs;
    }
    return _anchorMediaNs + (uint64_t)((double)(now - _anchorHostNs) * _speed);
}

- (uint64_t)hostTimeOf:(uint64_t)mediaNs {
    double offset = ((double)mediaNs - (double)_anchorMediaNs) / _speed;
    double host = (double)_anchorHostNs + offset;
    return host > 0.0 ? (uint64_t)host : 0u;
}

- (void)wake {
    pthread_mutex_lock(&lock);
    arrivals += 1u;
    pthread_cond_broadcast(&changed);
    pthread_mutex_unlock(&lock);
}

- (void)closeReaders {
    [_video stop];
    [_audio stop];
    _video = nil;
    _audio = nil;
}

- (void)openReadersFrom:(uint64_t)fromNs {
    [self closeReaders];
    _video = bh_mac_media_video_reader(_file, fromNs);
    _audio = bh_mac_media_audio_reader(_file, fromNs);
    __weak BhMacPlayer *player = self;
    dispatch_block_t arrived = ^{
        [player wake];
    };
    if (_video != nil) {
        _video->arrived = arrived;
        [_video fill];
    }
    if (_audio != nil) {
        _audio->arrived = arrived;
        [_audio fill];
    }
    _readFromNs = fromNs;
    _mediaEndNs = _passStartNs + fromNs;
    _delivered = NO;
    _soundFinished = NO;
}

- (BOOL)takeRequests {
    uint64_t now = bh_now_ns();
    BOOL reopen = seekRequested || requestedFile != _file;
    BOOL shouldRun = !paused && active && !ended;
    uint64_t position = reopen ? requestedSeekNs : [self positionAt:now];
    if (reopen || shouldRun != _running || requestedSpeed != _speed) {
        _anchorHostNs = now;
        _anchorMediaNs = position;
        _running = shouldRun;
        _speed = requestedSpeed;
        bh_mac_audio_pace_passive(audioPort, now, position, _running || ended ? _speed : 0.0, reopen);
    }
    if (reopen) {
        _file = requestedFile;
        _passStartNs = 0u;
        seekRequested = NO;
        _needsPoster = YES;
    }
    return reopen;
}

- (void)startClockForPort:(uint64_t)port {
    _needsPoster = NO;
    if (_running) {
        _anchorHostNs = bh_now_ns();
        bh_mac_audio_pace_passive(port, _anchorHostNs, _anchorMediaNs, _speed, false);
    }
}

- (void)publishVideo:(CMSampleBufferRef)sample dueNs:(uint64_t)dueNs {
    CVPixelBufferRef buffer = CMSampleBufferGetImageBuffer(sample);
    if (buffer != NULL) {
        [source publishPixelBuffer:buffer ptsNs:dueNs flags:bh_mac_media_frame_flags(buffer, _file->hasAlpha)];
    }
    _delivered = YES;
}

- (void)feedAudio:(CMSampleBufferRef)sample mediaNs:(uint64_t)mediaNs port:(uint64_t)port {
    CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sample);
    size_t bytes = block != NULL ? CMBlockBufferGetDataLength(block) : 0u;
    size_t frames = bytes / (sizeof(float) * BH_MAC_MEDIA_AUDIO_CHANNELS);
    if (frames == 0u) {
        return;
    }
    NSMutableData *decoded = [NSMutableData dataWithLength:bytes];
    if (CMBlockBufferCopyDataBytes(block, 0, bytes, decoded.mutableBytes) != noErr) {
        return;
    }
    _delivered = YES;
    bh_mac_audio_feed_passive(port, decoded.bytes, frames, BH_MAC_MEDIA_AUDIO_CHANNELS, mediaNs);
}

- (void)stopWithCode:(uint32_t)code detail:(uint64_t)detail {
    pthread_mutex_lock(&lock);
    if (!seekRequested && requestedFile == _file) {
        ended = YES;
    }
    pthread_mutex_unlock(&lock);
    bh_mac_push_event(BH_EV_SOURCE_STATE, code, sourceHandle, detail, 0u);
}

- (void)reachEnd {
    NSError *failure = [_video failure] ?: [_audio failure];
    if (failure != nil || !_delivered) {
        if (failure == nil && _readFromNs > 0u && [self isLooping]) {
            [self restartLoop];
            return;
        }
        [self stopWithCode:(uint32_t)failure.code detail:failure == nil ? BH_MAC_MEDIA_ENDED : 0u];
        return;
    }
    if ([self isLooping]) {
        [self restartLoop];
        return;
    }
    [self stopWithCode:0u detail:BH_MAC_MEDIA_ENDED];
}

- (BOOL)isLooping {
    pthread_mutex_lock(&lock);
    BOOL result = looping;
    pthread_mutex_unlock(&lock);
    return result;
}

- (void)restartLoop {
    _passStartNs = _mediaEndNs;
    [self openReadersFrom:0u];
}

- (void)sleepUnlessChangedFor:(uint64_t)wanted {
    uint64_t nanoseconds = MIN(wanted, BH_MAC_MEDIA_LONGEST_SLEEP_NS);
    struct timespec relative = {
        .tv_sec = (time_t)(nanoseconds / BH_MAC_NS_PER_SECOND),
        .tv_nsec = (long)(nanoseconds % BH_MAC_NS_PER_SECOND)
    };
    pthread_mutex_lock(&lock);
    if (!closed && !seekRequested && requestedFile == _file && requestedSpeed == _speed
        && (!paused && active && !ended) == _running && arrivals == _seenArrivals) {
        pthread_cond_timedwait_relative_np(&changed, &lock, &relative);
    }
    pthread_mutex_unlock(&lock);
}

- (BOOL)step {
    pthread_mutex_lock(&lock);
    if (closed) {
        pthread_mutex_unlock(&lock);
        return NO;
    }
    _seenArrivals = arrivals;
    BOOL reopen = [self takeRequests];
    if (!reopen && !_running && !_needsPoster) {
        pthread_cond_wait(&changed, &lock);
        pthread_mutex_unlock(&lock);
        return YES;
    }
    uint64_t port = audioPort;
    pthread_mutex_unlock(&lock);
    if (reopen) {
        [self openReadersFrom:_anchorMediaNs];
        return YES;
    }
    CMSampleBufferRef first = [_video next];
    BOOL startsPlayback = _needsPoster && (_video == nil || [_video isFilled] || (!_running && first != NULL));
    if (startsPlayback) {
        [self startClockForPort:port];
    }
    BOOL pictureKnown = !_needsPoster && (_video == nil || first != NULL || [_video isExhausted]);
    CMSampleBufferRef picture = pictureKnown ? first : NULL;
    CMSampleBufferRef sound = _running && !_needsPoster ? [_audio next] : NULL;
    BOOL soundEnded = _audio == nil || [_audio isExhausted];
    uint64_t soundNs = sound != NULL ? _passStartNs + bh_mac_media_time_ns(CMSampleBufferGetPresentationTimeStamp(sound)) : 0u;
    uint64_t readAhead = MAX(BH_MAC_MEDIA_AUDIO_READ_AHEAD_NS, (uint64_t)(BH_MAC_MEDIA_AUDIO_MIN_READ_AHEAD_NS * _speed));
    uint64_t soundWake = sound != NULL ? [self hostTimeOf:soundNs > readAhead ? soundNs - readAhead : 0u] : UINT64_MAX;
    if (soundWake <= bh_now_ns()) {
        _mediaEndNs = MAX(_mediaEndNs, soundNs + bh_mac_media_time_ns(CMSampleBufferGetDuration(sound)));
        [self feedAudio:sound mediaNs:soundNs port:port];
        [_audio dropSample];
        return YES;
    }
    if (_running && !_needsPoster && _audio != nil && soundEnded && !_soundFinished) {
        _soundFinished = YES;
        bh_mac_audio_finish_passive(port);
    }
    if (!_running) {
        if (picture != NULL) {
            [self publishVideo:picture dueNs:bh_now_ns()];
            [_video dropSample];
        } else if (!pictureKnown) {
            [self sleepUnlessChangedFor:BH_MAC_MEDIA_LONGEST_SLEEP_NS];
        }
        return YES;
    }
    if (picture == NULL && sound == NULL && pictureKnown && soundEnded) {
        uint64_t now = bh_now_ns();
        uint64_t end = [self hostTimeOf:_mediaEndNs];
        if (end > now) {
            [self sleepUnlessChangedFor:end - now];
        } else {
            [self reachEnd];
        }
        return YES;
    }
    uint64_t pictureNs = picture != NULL ? _passStartNs + bh_mac_media_time_ns(CMSampleBufferGetPresentationTimeStamp(picture)) : 0u;
    uint64_t pictureDue = picture != NULL ? [self hostTimeOf:pictureNs] : UINT64_MAX;
    uint64_t now = bh_now_ns();
    if (picture != NULL && (pictureDue <= now || startsPlayback)) {
        CMTime length = CMSampleBufferGetDuration(picture);
        _mediaEndNs = MAX(_mediaEndNs, pictureNs + bh_mac_media_time_ns(length));
        [self publishVideo:picture dueNs:pictureDue];
        [_video dropSample];
        return YES;
    }
    uint64_t wake = MIN(pictureDue, soundWake);
    if (wake > now) {
        [self sleepUnlessChangedFor:wake - now];
    }
    return YES;
}

- (void)run {
    pthread_setname_np("bloody.media");
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    BOOL running = YES;
    while (running) {
        @autoreleasepool {
            running = [self step];
        }
    }
    [self closeReaders];
    dispatch_semaphore_signal(exited);
}

- (void)close {
    pthread_mutex_lock(&lock);
    if (closed) {
        pthread_mutex_unlock(&lock);
        return;
    }
    closed = YES;
    uint64_t port = audioPort;
    audioPort = 0u;
    pthread_cond_broadcast(&changed);
    pthread_mutex_unlock(&lock);
    dispatch_semaphore_wait(exited, DISPATCH_TIME_FOREVER);
    if (port != 0u) {
        bh_audio_close(port);
    }
    bh_mac_activity_release();
}

- (void)setActive:(BOOL)value {
    pthread_mutex_lock(&lock);
    active = value;
    pthread_cond_broadcast(&changed);
    pthread_mutex_unlock(&lock);
}

- (BOOL)openAudioPortLocked:(BhMacMediaFile *)file {
    if (audioPort != 0u || file->audio.count == 0u) {
        return NO;
    }
    audioPort = bh_mac_audio_open_passive(BH_MAC_MEDIA_AUDIO_RATE, BH_MAC_MEDIA_AUDIO_CHANNELS);
    return audioPort != 0u;
}

- (void)announceAudioPortLocked {
    if (audioPort != 0u) {
        bh_mac_push_event(BH_EV_WEB_AUDIO_PORT, 0u, sourceHandle, audioPort, 0u);
    }
}

- (void)seekLockedTo:(double)milliseconds {
    requestedSeekNs = (uint64_t)(MIN(MAX(milliseconds, 0.0), BH_MAC_MEDIA_MAX_SEEK_MS) * 1e6);
    seekRequested = YES;
    ended = NO;
}

- (BOOL)applySettings:(NSDictionary<NSString *, NSString *> *)settings {
    NSString *action = settings[@"action"];
    if (action != nil && ![@[@"play", @"pause", @"restart"] containsObject:action]) {
        bh_common_set_error("media action must be play, pause or restart");
        return NO;
    }
    BhMacMediaFile *replacement = settings[@"path"] != nil ? bh_mac_media_load(settings) : nil;
    if (settings[@"path"] != nil && replacement == nil) {
        return NO;
    }
    pthread_mutex_lock(&lock);
    if (closed) {
        pthread_mutex_unlock(&lock);
        return NO;
    }
    double speed = bh_mac_setting_number(settings, @"speed", requestedSpeed);
    requestedSpeed = MIN(MAX(speed, BH_MAC_MEDIA_MIN_SPEED), BH_MAC_MEDIA_MAX_SPEED);
    looping = bh_mac_setting_flag(settings, @"loop", looping);
    if (replacement != nil) {
        requestedFile = replacement;
        if ([self openAudioPortLocked:replacement]) {
            [self announceAudioPortLocked];
        }
        [self seekLockedTo:0.0];
    }
    if (settings[@"seek_ms"] != nil) {
        [self seekLockedTo:bh_mac_setting_number(settings, @"seek_ms", 0.0)];
    }
    if ([action isEqualToString:@"restart"]) {
        [self seekLockedTo:0.0];
        paused = NO;
    } else if ([action isEqualToString:@"pause"]) {
        paused = YES;
    } else if ([action isEqualToString:@"play"]) {
        if (ended) {
            [self seekLockedTo:0.0];
        }
        paused = NO;
    }
    pthread_cond_broadcast(&changed);
    pthread_mutex_unlock(&lock);
    return YES;
}
@end

bool bh_mac_media_attach(BhMacSource *source, NSDictionary<NSString *, NSString *> *settings) {
    BhMacMediaFile *file = bh_mac_media_load(settings);
    if (file == nil) {
        return false;
    }
    BhMacPlayer *player = [[BhMacPlayer alloc] init];
    player->source = source;
    player->sourceHandle = source->handle;
    player->requestedFile = file;
    player->requestedSpeed = 1.0;
    player->looping = bh_mac_setting_flag(settings, @"loop", false);
    player->active = YES;
    NSMutableDictionary<NSString *, NSString *> *initial = [settings mutableCopy];
    [initial removeObjectForKey:@"path"];
    pthread_mutex_lock(&player->lock);
    [player seekLockedTo:bh_mac_setting_number(settings, @"seek_ms", 0.0)];
    pthread_mutex_unlock(&player->lock);
    [initial removeObjectForKey:@"seek_ms"];
    if (![player applySettings:initial]) {
        return false;
    }
    pthread_mutex_lock(&player->lock);
    [player openAudioPortLocked:file];
    pthread_mutex_unlock(&player->lock);
    bh_mac_activity_retain();
    NSThread *thread = [[NSThread alloc] initWithTarget:player selector:@selector(run) object:nil];
    [thread start];
    bool installed = bh_mac_source_install(source, ^(BOOL active) {
        [player setActive:active];
    }, ^{
        [player close];
    }, ^BOOL(NSDictionary<NSString *, NSString *> *update) {
        return [player applySettings:update];
    });
    if (installed) {
        pthread_mutex_lock(&player->lock);
        [player announceAudioPortLocked];
        pthread_mutex_unlock(&player->lock);
    }
    return installed;
}
