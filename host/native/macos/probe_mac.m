#import <AVFoundation/AVFoundation.h>
#import <Carbon/Carbon.h>
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <math.h>
#include <spawn.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>
#import "mac_internal.h"
#include "vcam_shared_mac.h"

#define BH_MAC_PROBE_PREFIX @"bobs-mac-"
#define BH_MAC_PROBE_WIDTH 320
#define BH_MAC_PROBE_HEIGHT 240
#define BH_MAC_PROBE_FPS 30
#define BH_MAC_PROBE_RATE 48000
#define BH_MAC_PROBE_AUDIO_CHUNK 1024
#define BH_MAC_PROBE_TIMEOUT_SECONDS 20.0
#define BH_MAC_PROBE_ALPHA_CODEC 2u

extern char **environ;

static NSString *bh_mac_probe_text(const uint8_t *bytes, size_t length) {
    return [[NSString alloc] initWithBytes:bytes length:length encoding:NSUTF8StringEncoding];
}

uint64_t bh_mac_probe_workspace(uint8_t *out, size_t cap) {
    @autoreleasepool {
        NSString *pattern = [NSTemporaryDirectory() stringByAppendingPathComponent:
            [BH_MAC_PROBE_PREFIX stringByAppendingString:@"XXXXXX"]];
        char path[1024];
        if (![pattern getFileSystemRepresentation:path maxLength:sizeof(path)] || mkdtemp(path) == NULL
            || out == NULL || strlen(path) > cap) {
            return 0u;
        }
        memcpy(out, path, strlen(path));
        return strlen(path);
    }
}

uint32_t bh_mac_probe_discard(const uint8_t *path, size_t length) {
    @autoreleasepool {
        NSString *directory = bh_mac_probe_text(path, length);
        if (![directory.lastPathComponent hasPrefix:BH_MAC_PROBE_PREFIX]) {
            return 0u;
        }
        return [NSFileManager.defaultManager removeItemAtPath:directory error:NULL] ? 1u : 0u;
    }
}

uint32_t bh_mac_probe_write_file(const uint8_t *path, size_t length, const uint8_t *bytes, size_t count) {
    @autoreleasepool {
        NSData *data = [NSData dataWithBytes:bytes length:count];
        return [data writeToFile:bh_mac_probe_text(path, length) atomically:YES] ? 1u : 0u;
    }
}

uint32_t bh_mac_probe_write_image(
    const uint8_t *path,
    size_t length,
    uint32_t width,
    uint32_t height,
    uint32_t left_rgba,
    uint32_t right_rgba
) {
    @autoreleasepool {
        NSString *file = bh_mac_probe_text(path, length);
        NSMutableData *pixels = [NSMutableData dataWithLength:(NSUInteger)width * height * 4u];
        uint8_t *bytes = pixels.mutableBytes;
        for (uint32_t y = 0; y < height; ++y) {
            for (uint32_t x = 0; x < width; ++x) {
                uint32_t rgba = x < width / 2u ? left_rgba : right_rgba;
                for (uint32_t channel = 0; channel < 4u; ++channel) {
                    bytes[(y * width + x) * 4u + channel] = (uint8_t)(rgba >> (24u - 8u * channel));
                }
            }
        }
        CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)pixels);
        CGImageRef image = CGImageCreate(width, height, 8, 32, (size_t)width * 4u, space,
                                         (CGBitmapInfo)kCGImageAlphaLast | kCGBitmapByteOrderDefault, provider, NULL,
                                         false, kCGRenderingIntentDefault);
        UTType *type = [UTType typeWithFilenameExtension:file.pathExtension];
        CGImageDestinationRef destination = CGImageDestinationCreateWithURL(
            (__bridge CFURLRef)[NSURL fileURLWithPath:file], (__bridge CFStringRef)type.identifier, 1, NULL);
        bool written = false;
        if (destination != NULL && image != NULL) {
            CGImageDestinationAddImage(destination, image, NULL);
            written = CGImageDestinationFinalize(destination);
        }
        if (destination != NULL) {
            CFRelease(destination);
        }
        CGImageRelease(image);
        CGDataProviderRelease(provider);
        CGColorSpaceRelease(space);
        return written ? 1u : 0u;
    }
}

static CMSampleBufferRef bh_mac_probe_tone(int64_t first_frame) CF_RETURNS_RETAINED {
    float pcm[BH_MAC_PROBE_AUDIO_CHUNK * 2];
    for (int frame = 0; frame < BH_MAC_PROBE_AUDIO_CHUNK; ++frame) {
        float value = 0.25f * sinf(2.0f * (float)M_PI * 440.0f * (float)(first_frame + frame) / BH_MAC_PROBE_RATE);
        pcm[frame * 2] = value;
        pcm[frame * 2 + 1] = value;
    }
    AudioStreamBasicDescription layout = {
        .mSampleRate = BH_MAC_PROBE_RATE,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
        .mBytesPerPacket = 8,
        .mFramesPerPacket = 1,
        .mBytesPerFrame = 8,
        .mChannelsPerFrame = 2,
        .mBitsPerChannel = 32
    };
    CMAudioFormatDescriptionRef format = NULL;
    CMAudioFormatDescriptionCreate(kCFAllocatorDefault, &layout, 0, NULL, 0, NULL, NULL, &format);
    CMBlockBufferRef block = NULL;
    CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, sizeof(pcm), kCFAllocatorDefault, NULL, 0, sizeof(pcm),
                                       kCMBlockBufferAssureMemoryNowFlag, &block);
    CMBlockBufferReplaceDataBytes(pcm, block, 0, sizeof(pcm));
    CMSampleBufferRef sample = NULL;
    CMAudioSampleBufferCreateReadyWithPacketDescriptions(kCFAllocatorDefault, block, format, BH_MAC_PROBE_AUDIO_CHUNK,
                                                         CMTimeMake(first_frame, BH_MAC_PROBE_RATE), NULL, &sample);
    CFRelease(block);
    CFRelease(format);
    return sample;
}

static bool bh_mac_probe_append_picture(
    AVAssetWriterInputPixelBufferAdaptor *adaptor,
    uint32_t index,
    uint32_t frames,
    uint8_t alpha
) {
    CVPixelBufferRef buffer = bh_mac_new_bgra_buffer(BH_MAC_PROBE_WIDTH, BH_MAC_PROBE_HEIGHT);
    if (buffer == NULL) {
        return false;
    }
    bool early = index < frames / 2u;
    uint8_t color[4] = {early ? 30 : 220, 30, early ? 220 : 30, alpha};
    CVBufferSetAttachment(buffer, kCVImageBufferAlphaChannelModeKey, kCVImageBufferAlphaChannelMode_StraightAlpha,
                          kCVAttachmentMode_ShouldPropagate);
    CVPixelBufferLockBaseAddress(buffer, 0);
    uint8_t *base = CVPixelBufferGetBaseAddress(buffer);
    size_t stride = CVPixelBufferGetBytesPerRow(buffer);
    for (int y = 0; y < BH_MAC_PROBE_HEIGHT; ++y) {
        for (int x = 0; x < BH_MAC_PROBE_WIDTH; ++x) {
            memcpy(base + (size_t)y * stride + (size_t)x * 4u, color, sizeof(color));
        }
    }
    CVPixelBufferUnlockBaseAddress(buffer, 0);
    bool appended = [adaptor appendPixelBuffer:buffer withPresentationTime:CMTimeMake(index, BH_MAC_PROBE_FPS)];
    CVPixelBufferRelease(buffer);
    return appended;
}

static bool bh_mac_probe_fill_writer(
    AVAssetWriterInput *video,
    AVAssetWriterInputPixelBufferAdaptor *adaptor,
    AVAssetWriterInput *audio,
    uint32_t frames,
    uint8_t alpha
) {
    uint32_t picture = 0u;
    int64_t sound = 0;
    int64_t sound_end = audio != nil ? (int64_t)frames * BH_MAC_PROBE_RATE / BH_MAC_PROBE_FPS : 0;
    uint64_t deadline = bh_now_ns() + (uint64_t)(BH_MAC_PROBE_TIMEOUT_SECONDS * 1e9);
    while (picture < frames || sound < sound_end) {
        if (bh_now_ns() > deadline) {
            return false;
        }
        bool picture_first = picture < frames
            && (sound >= sound_end || (int64_t)picture * BH_MAC_PROBE_RATE / BH_MAC_PROBE_FPS <= sound);
        if (picture < frames && video.readyForMoreMediaData && (picture_first || !audio.readyForMoreMediaData)) {
            if (!bh_mac_probe_append_picture(adaptor, picture, frames, alpha)) {
                return false;
            }
            if (++picture == frames) {
                [video markAsFinished];
            }
        } else if (sound < sound_end && audio.readyForMoreMediaData) {
            CMSampleBufferRef sample = bh_mac_probe_tone(sound);
            bool appended = [audio appendSampleBuffer:sample];
            CFRelease(sample);
            if (!appended) {
                return false;
            }
            sound += BH_MAC_PROBE_AUDIO_CHUNK;
            if (sound >= sound_end) {
                [audio markAsFinished];
            }
        } else {
            usleep(1000);
        }
    }
    return true;
}

static NSDictionary *bh_mac_probe_video_settings(uint32_t codec) {
    NSMutableDictionary *settings = [NSMutableDictionary dictionary];
    settings[AVVideoCodecKey] = codec == 0u ? AVVideoCodecTypeH264 : AVVideoCodecTypeHEVC;
    settings[AVVideoWidthKey] = @(BH_MAC_PROBE_WIDTH);
    settings[AVVideoHeightKey] = @(BH_MAC_PROBE_HEIGHT);
    settings[AVVideoColorPropertiesKey] = @{
        AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
        AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
    };
    if (codec == BH_MAC_PROBE_ALPHA_CODEC) {
        settings[AVVideoCodecKey] = AVVideoCodecTypeAppleProRes4444;
    }
    return settings;
}

uint32_t bh_mac_probe_write_media(const uint8_t *path, size_t length, uint32_t codec, uint32_t frames, uint32_t with_audio) {
    @autoreleasepool {
        NSURL *url = [NSURL fileURLWithPath:bh_mac_probe_text(path, length)];
        AVFileType container = codec == BH_MAC_PROBE_ALPHA_CODEC ? AVFileTypeQuickTimeMovie : AVFileTypeMPEG4;
        AVAssetWriter *writer = [AVAssetWriter assetWriterWithURL:url fileType:container error:NULL];
        AVAssetWriterInput *video = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo
                                                                       outputSettings:bh_mac_probe_video_settings(codec)];
        AVAssetWriterInputPixelBufferAdaptor *adaptor = [AVAssetWriterInputPixelBufferAdaptor
            assetWriterInputPixelBufferAdaptorWithAssetWriterInput:video sourcePixelBufferAttributes:nil];
        [writer addInput:video];
        AVAssetWriterInput *audio = nil;
        if (with_audio != 0u) {
            audio = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio outputSettings:@{
                AVFormatIDKey: @(kAudioFormatMPEG4AAC),
                AVSampleRateKey: @(BH_MAC_PROBE_RATE),
                AVNumberOfChannelsKey: @2,
                AVEncoderBitRateKey: @128000
            }];
            [writer addInput:audio];
        }
        if (![writer startWriting]) {
            return 0u;
        }
        [writer startSessionAtSourceTime:kCMTimeZero];
        uint8_t alpha = codec == BH_MAC_PROBE_ALPHA_CODEC ? 128u : 255u;
        if (!bh_mac_probe_fill_writer(video, adaptor, audio, frames, alpha)) {
            [writer cancelWriting];
            return 0u;
        }
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        [writer finishWritingWithCompletionHandler:^{
            dispatch_semaphore_signal(done);
        }];
        bool finished = bh_mac_wait_semaphore(done, BH_MAC_PROBE_TIMEOUT_SECONDS);
        return finished && writer.status == AVAssetWriterStatusCompleted ? 1u : 0u;
    }
}

static int bh_mac_probe_run(NSArray<NSString *> *arguments, NSMutableData *captured) {
    char *argv[16] = {0};
    for (NSUInteger index = 0; index < arguments.count && index < 15u; ++index) {
        argv[index] = (char *)arguments[index].fileSystemRepresentation;
    }
    int pipe_ends[2];
    if (pipe(pipe_ends) != 0) {
        return -1;
    }
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_adddup2(&actions, pipe_ends[1], STDOUT_FILENO);
    posix_spawn_file_actions_addclose(&actions, pipe_ends[0]);
    pid_t child = 0;
    int spawned = posix_spawnp(&child, argv[0], &actions, NULL, argv, environ);
    posix_spawn_file_actions_destroy(&actions);
    close(pipe_ends[1]);
    char chunk[256];
    for (ssize_t read_bytes = read(pipe_ends[0], chunk, sizeof(chunk)); spawned == 0 && read_bytes > 0;
         read_bytes = read(pipe_ends[0], chunk, sizeof(chunk))) {
        [captured appendBytes:chunk length:(NSUInteger)read_bytes];
    }
    close(pipe_ends[0]);
    int status = 0;
    if (spawned != 0 || waitpid(child, &status, 0) != child) {
        return -1;
    }
    return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}

uint32_t bh_mac_probe_compile(
    const uint8_t *source,
    size_t source_length,
    const uint8_t *include,
    size_t include_length,
    const uint8_t *output,
    size_t output_length,
    uint32_t shared
) {
    @autoreleasepool {
        NSMutableArray<NSString *> *arguments = [@[
            @"clang", @"-Wall", @"-Wextra", @"-Werror", @"-I", bh_mac_probe_text(include, include_length),
            bh_mac_probe_text(source, source_length), @"-o", bh_mac_probe_text(output, output_length)
        ] mutableCopy];
        [arguments addObjectsFromArray:shared != 0u ? @[@"-dynamiclib"]
                                                    : @[@"-framework", @"IOSurface", @"-framework", @"CoreFoundation"]];
        return bh_mac_probe_run(arguments, [NSMutableData data]) == 0 ? 1u : 0u;
    }
}

uint32_t bh_mac_probe_vcam_read(
    const uint8_t *consumer,
    size_t length,
    uint32_t x,
    uint32_t y,
    uint64_t *out,
    size_t count
) {
    @autoreleasepool {
        NSString *name = [NSString stringWithFormat:@BH_MAC_VCAM_NAME_FORMAT, (int)getpid()];
        NSMutableData *captured = [NSMutableData data];
        int status = bh_mac_probe_run(
            @[bh_mac_probe_text(consumer, length), name, [@(x) stringValue], [@(y) stringValue]], captured);
        if (status != 0 || out == NULL) {
            return (uint32_t)(status == 0 ? 0 : 100 + status);
        }
        NSString *line = [[NSString alloc] initWithData:captured encoding:NSUTF8StringEncoding];
        NSScanner *scanner = [NSScanner scannerWithString:line];
        for (size_t index = 0; index < count; ++index) {
            unsigned long long value = 0u;
            if (![scanner scanUnsignedLongLong:&value]) {
                return 0u;
            }
            out[index] = value;
        }
        return 1u;
    }
}

uint32_t bh_mac_probe_hotkey_press(uint64_t handle, uint32_t pressed) {
    EventRef event = NULL;
    EventHotKeyID identifier = {.signature = 'BOBS', .id = (UInt32)handle};
    if (CreateEvent(NULL, kEventClassKeyboard, pressed != 0u ? kEventHotKeyPressed : kEventHotKeyReleased,
                    GetCurrentEventTime(), kEventAttributeNone, &event) != noErr) {
        return 0u;
    }
    SetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID, sizeof(identifier), &identifier);
    OSStatus status = PostEventToQueue(GetMainEventQueue(), event, kEventPriorityStandard);
    ReleaseEvent(event);
    return status == noErr ? 1u : 0u;
}
