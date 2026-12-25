#import <AVFoundation/AVFoundation.h>
#include <pthread.h>
#include <string.h>
#import "mac_internal.h"

#define BH_MAC_MEDIA_AUDIO_RATE 48000u
#define BH_MAC_MEDIA_AUDIO_CHANNELS 2u
#define BH_MAC_MEDIA_AUDIO_LEAD_NS 100000000ull
#define BH_MAC_MEDIA_LOAD_TIMEOUT_SECONDS 10.0
#define BH_MAC_MEDIA_MIN_SPEED 0.1
#define BH_MAC_MEDIA_MAX_SPEED 8.0
#define BH_MAC_MEDIA_HD_HEIGHT 720
#define BH_MAC_MEDIA_MAX_SEEK_MS ((double)(INT64_MAX / 1000000ll))
#define BH_MAC_MEDIA_ENDED 1u

@interface BhMacMediaFile : NSObject {
@public
    AVURLAsset *asset;
    AVAssetTrack *video;
    NSArray<AVAssetTrack *> *audio;
    BOOL wantsBgra;
    BOOL hasAlpha;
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

static void bh_mac_media_inspect_format(BhMacMediaFile *file) {
    AVAssetTrack *track = file->video;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [track loadValuesAsynchronouslyForKeys:@[@"formatDescriptions"] completionHandler:^{
        dispatch_semaphore_signal(done);
    }];
    file->wantsBgra = YES;
    if (!bh_mac_wait_semaphore(done, BH_MAC_MEDIA_LOAD_TIMEOUT_SECONDS)) {
        return;
    }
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
    file->audio = bh_mac_media_tracks(file->asset, AVMediaTypeAudio);
    if (file->video == nil && file->audio.count == 0u) {
        bh_common_set_error("media file has no decodable video or audio track");
        return nil;
    }
    if (file->video != nil) {
        bh_mac_media_inspect_format(file);
    }
    return file;
}

@interface BhMacTrackReader : NSObject {
@public
    AVAssetReader *reader;
    AVAssetReaderOutput *output;
    CMSampleBufferRef next;
    BOOL finished;
}
@end

@implementation BhMacTrackReader
- (void)dropSample {
    if (next != NULL) {
        CFRelease(next);
        next = NULL;
    }
}

- (CMSampleBufferRef)peek {
    while (next == NULL && !finished) {
        next = [output copyNextSampleBuffer];
        if (next == NULL) {
            finished = YES;
        } else if (CMSampleBufferGetNumSamples(next) <= 0) {
            [self dropSample];
        }
    }
    return next;
}

- (NSError *)failure {
    return reader.error;
}

- (void)dealloc {
    [self dropSample];
    [reader cancelReading];
}
@end

static BhMacTrackReader *bh_mac_media_start_reader(AVAsset *asset, AVAssetReaderOutput *output, uint64_t from_ns) {
    NSError *error = nil;
    AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:asset error:&error];
    if (reader == nil || ![reader canAddOutput:output]) {
        return nil;
    }
    output.alwaysCopiesSampleData = NO;
    reader.timeRange = CMTimeRangeMake(CMTimeMake((int64_t)from_ns, (int32_t)BH_MAC_NS_PER_SECOND), kCMTimePositiveInfinity);
    [reader addOutput:output];
    if (![reader startReading]) {
        return nil;
    }
    BhMacTrackReader *track = [[BhMacTrackReader alloc] init];
    track->reader = reader;
    track->output = output;
    return track;
}

static BhMacTrackReader *bh_mac_media_video_reader(BhMacMediaFile *file, uint64_t from_ns) {
    if (file->video == nil) {
        return nil;
    }
    OSType format = file->wantsBgra ? kCVPixelFormatType_32BGRA : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
    NSDictionary *settings = @{
        (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(format),
        (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (__bridge NSString *)kCVPixelBufferMetalCompatibilityKey: @YES
    };
    AVAssetReaderTrackOutput *output = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:file->video
                                                                                  outputSettings:settings];
    return bh_mac_media_start_reader(file->asset, output, from_ns);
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
    return bh_mac_media_start_reader(file->asset, output, from_ns);
}

static uint64_t bh_mac_media_time_ns(CMTime time) {
    if (!CMTIME_IS_NUMERIC(time)) {
        return 0u;
    }
    int64_t value = CMTimeConvertScale(time, (int32_t)BH_MAC_NS_PER_SECOND, kCMTimeRoundingMethod_RoundHalfAwayFromZero).value;
    return value > 0 ? (uint64_t)value : 0u;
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
    double _speed;
    double _resamplePhase;
    BOOL _running;
    BOOL _needsPoster;
    BOOL _delivered;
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
    if (!_running || now <= _anchorHostNs) {
        return _anchorMediaNs;
    }
    return _anchorMediaNs + (uint64_t)((double)(now - _anchorHostNs) * _speed);
}

- (uint64_t)hostTimeOf:(uint64_t)mediaNs {
    double offset = ((double)mediaNs - (double)_anchorMediaNs) / _speed;
    double host = (double)_anchorHostNs + offset;
    return host > 0.0 ? (uint64_t)host : 0u;
}

- (void)openReadersFrom:(uint64_t)fromNs {
    _video = bh_mac_media_video_reader(_file, fromNs);
    _audio = bh_mac_media_audio_reader(_file, fromNs);
    _readFromNs = fromNs;
    _mediaEndNs = fromNs;
    _resamplePhase = 0.0;
    _delivered = NO;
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
    }
    if (reopen) {
        _file = requestedFile;
        seekRequested = NO;
        _needsPoster = YES;
    }
    return reopen;
}

- (void)publishVideo:(CMSampleBufferRef)sample dueNs:(uint64_t)dueNs {
    CVPixelBufferRef buffer = CMSampleBufferGetImageBuffer(sample);
    if (buffer != NULL) {
        [source publishPixelBuffer:buffer ptsNs:dueNs flags:bh_mac_media_frame_flags(buffer, _file->hasAlpha)];
    }
    _needsPoster = NO;
    _delivered = YES;
}

- (void)feedAudio:(CMSampleBufferRef)sample dueNs:(uint64_t)dueNs port:(uint64_t)port {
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
    const float *input = decoded.bytes;
    if (_speed == 1.0) {
        bh_mac_audio_feed_passive(port, input, frames, BH_MAC_MEDIA_AUDIO_CHANNELS, dueNs);
        return;
    }
    size_t capacity = (size_t)((double)frames / _speed) + 2u;
    NSMutableData *resampled = [NSMutableData dataWithLength:capacity * sizeof(float) * BH_MAC_MEDIA_AUDIO_CHANNELS];
    float *output = resampled.mutableBytes;
    size_t produced = 0u;
    double phase = _resamplePhase;
    for (; phase < (double)frames && produced < capacity; phase += _speed, ++produced) {
        size_t first = (size_t)phase;
        size_t second = MIN(first + 1u, frames - 1u);
        float mix = (float)(phase - (double)first);
        for (uint32_t channel = 0; channel < BH_MAC_MEDIA_AUDIO_CHANNELS; ++channel) {
            float a = input[first * BH_MAC_MEDIA_AUDIO_CHANNELS + channel];
            float b = input[second * BH_MAC_MEDIA_AUDIO_CHANNELS + channel];
            output[produced * BH_MAC_MEDIA_AUDIO_CHANNELS + channel] = a + (b - a) * mix;
        }
    }
    _resamplePhase = phase - (double)frames;
    bh_mac_audio_feed_passive(port, output, produced, BH_MAC_MEDIA_AUDIO_CHANNELS, dueNs);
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
    _anchorHostNs = MAX([self hostTimeOf:_mediaEndNs], _anchorHostNs);
    _anchorMediaNs = 0u;
    [self openReadersFrom:0u];
}

- (void)sleepUnlessChangedFor:(uint64_t)nanoseconds {
    struct timespec relative = {
        .tv_sec = (time_t)(nanoseconds / BH_MAC_NS_PER_SECOND),
        .tv_nsec = (long)(nanoseconds % BH_MAC_NS_PER_SECOND)
    };
    pthread_mutex_lock(&lock);
    if (!closed && !seekRequested && requestedFile == _file && requestedSpeed == _speed
        && (!paused && active && !ended) == _running) {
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
    CMSampleBufferRef picture = [_video peek];
    CMSampleBufferRef sound = _running ? [_audio peek] : NULL;
    if (picture == NULL && (_video == nil || _video->finished)) {
        _needsPoster = NO;
    }
    if (!_running) {
        if (picture != NULL) {
            [self publishVideo:picture dueNs:bh_now_ns()];
            [_video dropSample];
        }
        return YES;
    }
    if (picture == NULL && sound == NULL) {
        uint64_t now = bh_now_ns();
        uint64_t end = [self hostTimeOf:_mediaEndNs];
        if (end > now) {
            [self sleepUnlessChangedFor:end - now];
        } else {
            [self reachEnd];
        }
        return YES;
    }
    uint64_t pictureNs = picture != NULL ? bh_mac_media_time_ns(CMSampleBufferGetPresentationTimeStamp(picture)) : 0u;
    uint64_t soundNs = sound != NULL ? bh_mac_media_time_ns(CMSampleBufferGetPresentationTimeStamp(sound)) : 0u;
    uint64_t pictureDue = picture != NULL ? [self hostTimeOf:pictureNs] : UINT64_MAX;
    uint64_t soundDue = sound != NULL ? [self hostTimeOf:soundNs] : UINT64_MAX;
    uint64_t soundWake = sound != NULL && soundDue > BH_MAC_MEDIA_AUDIO_LEAD_NS ? soundDue - BH_MAC_MEDIA_AUDIO_LEAD_NS
                                                                               : soundDue;
    uint64_t wake = MIN(pictureDue, soundWake);
    uint64_t now = bh_now_ns();
    if (wake > now && !(_needsPoster && picture != NULL)) {
        [self sleepUnlessChangedFor:wake - now];
        return YES;
    }
    if (picture != NULL && (pictureDue <= soundWake || _needsPoster)) {
        CMTime length = CMSampleBufferGetDuration(picture);
        _mediaEndNs = MAX(_mediaEndNs, pictureNs + bh_mac_media_time_ns(length));
        [self publishVideo:picture dueNs:pictureDue];
        [_video dropSample];
        return YES;
    }
    _mediaEndNs = MAX(_mediaEndNs, soundNs + bh_mac_media_time_ns(CMSampleBufferGetDuration(sound)));
    [self feedAudio:sound dueNs:soundDue port:port];
    [_audio dropSample];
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
    _video = nil;
    _audio = nil;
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
