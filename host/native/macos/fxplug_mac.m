#import <AudioToolbox/AudioToolbox.h>
#include <dlfcn.h>
#include <string.h>
#import "mac_internal.h"
#include "bloody_plugin.h"

#define BH_MAC_FX_SLICE_FRAMES 4096u
#define BH_MAC_FX_MAX_CHANNELS 2u
#define BH_MAC_FX_INSTANTIATE_SECONDS 5.0

@interface BhMacPluginLibrary : NSObject {
@public
    NSString *path;
    void *image;
    BobsPluginExport exported;
    uint32_t users;
}
@end

@implementation BhMacPluginLibrary
@end

@interface BhMacEffectUnit : NSObject {
@public
    uint64_t handle;
    uint32_t channels;
    AudioUnit unit;
    double sampleTime;
    const float *input;
    UInt32 inputFrames;
    BhMacPluginLibrary *library;
    void *filter;
    BOOL closed;
}
@end

static NSMutableDictionary<NSString *, BhMacPluginLibrary *> *bh_mac_plugin_libraries(void) {
    static NSMutableDictionary<NSString *, BhMacPluginLibrary *> *libraries;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        libraries = [NSMutableDictionary dictionary];
    });
    return libraries;
}

static void bh_mac_plugin_log(void *context, uint32_t level, const char *message) {
    (void)context;
    if (level >= BOBS_LOG_WARNING && message != NULL) {
        NSLog(@"bloody plugin: %s", message);
    }
}

static BhMacPluginLibrary *bh_mac_plugin_load_locked(NSString *path) {
    static const BobsPluginHost host = {
        .struct_size = sizeof(BobsPluginHost),
        .abi_version = BOBS_PLUGIN_ABI_VERSION,
        .log = bh_mac_plugin_log,
        .now_ns = bh_now_ns
    };
    void *image = dlopen(path.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL);
    BobsPluginEntryFn entry = image != NULL ? (BobsPluginEntryFn)dlsym(image, BOBS_PLUGIN_ENTRY_SYMBOL) : NULL;
    BhMacPluginLibrary *library = [[BhMacPluginLibrary alloc] init];
    library->path = path;
    library->image = image;
    library->exported.struct_size = sizeof(library->exported);
    bool entered = entry != NULL && entry(&host, &library->exported) != 0u;
    const BobsAudioFilterVtable *filter = entered ? library->exported.audio_filter : NULL;
    if (!entered || library->exported.manifest.abi_version != BOBS_PLUGIN_ABI_VERSION || filter == NULL
        || filter->create == NULL || filter->process_interleaved_f32 == NULL || filter->destroy == NULL) {
        if (entered && library->exported.shutdown != NULL) {
            library->exported.shutdown();
        }
        if (image != NULL) {
            dlclose(image);
        }
        bh_common_set_error("not a loadable Bloody-OBS audio filter plugin");
        return nil;
    }
    return library;
}

static BhMacPluginLibrary *bh_mac_plugin_retain(NSString *path) {
    NSMutableDictionary<NSString *, BhMacPluginLibrary *> *libraries = bh_mac_plugin_libraries();
    @synchronized(libraries) {
        BhMacPluginLibrary *library = libraries[path] ?: bh_mac_plugin_load_locked(path);
        if (library != nil) {
            libraries[path] = library;
            library->users += 1u;
        }
        return library;
    }
}

static void bh_mac_plugin_release(BhMacPluginLibrary *library) {
    NSMutableDictionary<NSString *, BhMacPluginLibrary *> *libraries = bh_mac_plugin_libraries();
    @synchronized(libraries) {
        if (--library->users > 0u) {
            return;
        }
        if (library->exported.shutdown != NULL) {
            library->exported.shutdown();
        }
        dlclose(library->image);
        [libraries removeObjectForKey:library->path];
    }
}

@implementation BhMacEffectUnit
- (void)close {
    @synchronized(self) {
        if (closed) {
            return;
        }
        closed = YES;
        if (unit != NULL) {
            AudioUnitUninitialize(unit);
            AudioComponentInstanceDispose(unit);
            unit = NULL;
        }
        if (library != nil) {
            if (filter != NULL) {
                library->exported.audio_filter->destroy(filter);
                filter = NULL;
            }
            bh_mac_plugin_release(library);
            library = nil;
        }
    }
}

- (void)dealloc {
    [self close];
}
@end

static OSStatus bh_mac_fx_supply(
    void *context,
    AudioUnitRenderActionFlags *flags,
    const AudioTimeStamp *time,
    UInt32 bus,
    UInt32 frames,
    AudioBufferList *buffers
) {
    (void)flags;
    (void)time;
    (void)bus;
    BhMacEffectUnit *effect = (__bridge BhMacEffectUnit *)context;
    for (UInt32 channel = 0; channel < buffers->mNumberBuffers; ++channel) {
        float *destination = buffers->mBuffers[channel].mData;
        for (UInt32 frame = 0; frame < frames; ++frame) {
            destination[frame] = frame < effect->inputFrames ? effect->input[frame * effect->channels + channel] : 0.0f;
        }
    }
    return noErr;
}

static bool bh_mac_fx_configure(BhMacEffectUnit *effect, uint32_t rate) {
    AudioStreamBasicDescription format = {
        .mSampleRate = rate,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
        .mBytesPerPacket = sizeof(float),
        .mFramesPerPacket = 1,
        .mBytesPerFrame = sizeof(float),
        .mChannelsPerFrame = effect->channels,
        .mBitsPerChannel = 32
    };
    UInt32 slice = BH_MAC_FX_SLICE_FRAMES;
    AURenderCallbackStruct supply = {.inputProc = bh_mac_fx_supply, .inputProcRefCon = (__bridge void *)effect};
    return AudioUnitSetProperty(effect->unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &format,
                                sizeof(format)) == noErr
        && AudioUnitSetProperty(effect->unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &format,
                                sizeof(format)) == noErr
        && AudioUnitSetProperty(effect->unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &slice,
                                sizeof(slice)) == noErr
        && AudioUnitSetProperty(effect->unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &supply,
                                sizeof(supply)) == noErr
        && AudioUnitInitialize(effect->unit) == noErr;
}

static AudioUnit bh_mac_fx_instantiate(AudioComponent component) {
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block AudioUnit created = NULL;
    __block BOOL abandoned = NO;
    NSObject *gate = [[NSObject alloc] init];
    AudioComponentInstantiate(component, 0, ^(AudioComponentInstance instance, OSStatus status) {
        @synchronized(gate) {
            if (abandoned && instance != NULL) {
                AudioComponentInstanceDispose(instance);
            } else {
                created = status == noErr ? instance : NULL;
            }
        }
        dispatch_semaphore_signal(done);
    });
    bh_mac_wait_semaphore(done, BH_MAC_FX_INSTANTIATE_SECONDS);
    @synchronized(gate) {
        abandoned = created == NULL;
        return created;
    }
}

static BhMacEffectUnit *bh_mac_fx_new(uint32_t rate, uint32_t channels) {
    if (rate < 8000u || rate > 384000u || channels == 0u || channels > BH_MAC_FX_MAX_CHANNELS) {
        bh_common_set_error("audio effects take 1 or 2 channels at 8 to 384 kHz");
        return nil;
    }
    BhMacEffectUnit *effect = [[BhMacEffectUnit alloc] init];
    effect->channels = channels;
    return effect;
}

uint64_t bh_mac_fx_open_unit(uint32_t type, uint32_t subtype, uint32_t manufacturer, uint32_t rate, uint32_t channels) {
    @autoreleasepool {
        BhMacEffectUnit *effect = bh_mac_fx_new(rate, channels);
        if (effect == nil) {
            return 0u;
        }
        AudioComponentDescription wanted = {
            .componentType = type,
            .componentSubType = subtype,
            .componentManufacturer = manufacturer
        };
        AudioComponent component = type == kAudioUnitType_Effect || type == kAudioUnitType_MusicEffect
            ? AudioComponentFindNext(NULL, &wanted)
            : NULL;
        effect->unit = component != NULL ? bh_mac_fx_instantiate(component) : NULL;
        if (effect->unit == NULL || !bh_mac_fx_configure(effect, rate)) {
            bh_common_set_error("the AudioUnit effect is missing or rejects this stream format");
            return 0u;
        }
        effect->handle = bh_mac_register(effect);
        return effect->handle;
    }
}

uint64_t bh_mac_fx_open_plugin(const uint8_t *path, size_t length, uint32_t rate, uint32_t channels) {
    @autoreleasepool {
        NSString *location = path != NULL && length > 0u
            ? [[NSString alloc] initWithBytes:path length:length encoding:NSUTF8StringEncoding]
            : nil;
        if (location == nil) {
            bh_common_set_error("plugin path is missing or not UTF-8");
            return 0u;
        }
        BhMacEffectUnit *effect = bh_mac_fx_new(rate, channels);
        if (effect == nil) {
            return 0u;
        }
        effect->library = bh_mac_plugin_retain(location);
        if (effect->library == nil) {
            return 0u;
        }
        effect->filter = effect->library->exported.audio_filter->create(rate, channels);
        if (effect->filter == NULL) {
            bh_common_set_error("the plugin refused to create a filter for this format");
            return 0u;
        }
        effect->handle = bh_mac_register(effect);
        return effect->handle;
    }
}

uint64_t bh_mac_fx_list_units(BhDevice *out, size_t cap) {
    @autoreleasepool {
        uint64_t count = 0u;
        const OSType types[] = {kAudioUnitType_Effect, kAudioUnitType_MusicEffect};
        for (size_t kind = 0; kind < sizeof(types) / sizeof(types[0]); ++kind) {
            AudioComponentDescription wanted = {.componentType = types[kind]};
            for (AudioComponent component = AudioComponentFindNext(NULL, &wanted); component != NULL;
                 component = AudioComponentFindNext(component, &wanted)) {
                AudioComponentDescription found = {0};
                CFStringRef name = NULL;
                if (AudioComponentGetDescription(component, &found) != noErr) {
                    continue;
                }
                AudioComponentCopyName(component, &name);
                NSString *title = (__bridge_transfer NSString *)name ?: @"";
                if (out != NULL && count < cap) {
                    BhDevice *device = &out[count];
                    memset(device, 0, sizeof(*device));
                    device->id = ((uint64_t)found.componentSubType << 32) | found.componentManufacturer;
                    device->kind = found.componentType;
                    bh_mac_copy_text(device->name, sizeof(device->name), title);
                    bh_mac_copy_text(device->uid, sizeof(device->uid),
                                     [NSString stringWithFormat:@"au:%u:%u:%u", (unsigned)found.componentType,
                                                                (unsigned)found.componentSubType,
                                                                (unsigned)found.componentManufacturer]);
                }
                count += 1u;
            }
        }
        return count;
    }
}

uint32_t bh_mac_fx_set_param(uint64_t handle, uint32_t parameter, float value) {
    @autoreleasepool {
        BhMacEffectUnit *effect = bh_mac_lookup(handle, BhMacEffectUnit.class);
        @synchronized(effect) {
            if (effect == nil || effect->closed) {
                return 0u;
            }
            if (effect->unit != NULL) {
                return AudioUnitSetParameter(effect->unit, parameter, kAudioUnitScope_Global, 0, value, 0) == noErr ? 1u : 0u;
            }
            const BobsAudioFilterVtable *table = effect->library->exported.audio_filter;
            return table->set_param_f32 != NULL ? table->set_param_f32(effect->filter, parameter, value) : 0u;
        }
    }
}

static bool bh_mac_fx_render(BhMacEffectUnit *effect, float *pcm, UInt32 frames) {
    struct {
        AudioBufferList list;
        AudioBuffer second[BH_MAC_FX_MAX_CHANNELS - 1u];
    } output;
    float planes[BH_MAC_FX_MAX_CHANNELS][BH_MAC_FX_SLICE_FRAMES];
    output.list.mNumberBuffers = effect->channels;
    for (uint32_t channel = 0; channel < effect->channels; ++channel) {
        output.list.mBuffers[channel] = (AudioBuffer){
            .mNumberChannels = 1,
            .mDataByteSize = frames * (UInt32)sizeof(float),
            .mData = planes[channel]
        };
    }
    AudioTimeStamp time = {.mSampleTime = effect->sampleTime, .mFlags = kAudioTimeStampSampleTimeValid};
    AudioUnitRenderActionFlags flags = 0;
    effect->input = pcm;
    effect->inputFrames = frames;
    OSStatus status = AudioUnitRender(effect->unit, &flags, &time, 0, frames, &output.list);
    effect->input = NULL;
    effect->inputFrames = 0u;
    if (status != noErr) {
        return false;
    }
    effect->sampleTime += frames;
    for (uint32_t channel = 0; channel < effect->channels; ++channel) {
        const float *rendered = output.list.mBuffers[channel].mData;
        for (UInt32 frame = 0; frame < frames; ++frame) {
            pcm[frame * effect->channels + channel] = rendered[frame];
        }
    }
    return true;
}

uint32_t bh_mac_fx_process(uint64_t handle, float *pcm, size_t samples) {
    @autoreleasepool {
        BhMacEffectUnit *effect = bh_mac_lookup(handle, BhMacEffectUnit.class);
        @synchronized(effect) {
            if (effect == nil || effect->closed || pcm == NULL || samples % effect->channels != 0u) {
                return 0u;
            }
            size_t frames = samples / effect->channels;
            if (effect->unit == NULL) {
                effect->library->exported.audio_filter->process_interleaved_f32(effect->filter, pcm, frames);
                return 1u;
            }
            for (size_t done = 0; done < frames; done += BH_MAC_FX_SLICE_FRAMES) {
                UInt32 slice = (UInt32)MIN(frames - done, (size_t)BH_MAC_FX_SLICE_FRAMES);
                if (!bh_mac_fx_render(effect, pcm + done * effect->channels, slice)) {
                    return 0u;
                }
            }
            return 1u;
        }
    }
}

uint64_t bh_mac_fx_save_state(uint64_t handle, uint8_t *out, size_t cap) {
    @autoreleasepool {
        BhMacEffectUnit *effect = bh_mac_lookup(handle, BhMacEffectUnit.class);
        @synchronized(effect) {
            if (effect == nil || effect->closed) {
                return 0u;
            }
            if (effect->unit == NULL) {
                const BobsAudioFilterVtable *table = effect->library->exported.audio_filter;
                return table->save_state != NULL ? table->save_state(effect->filter, out, cap) : 0u;
            }
            CFPropertyListRef state = NULL;
            UInt32 size = sizeof(state);
            if (AudioUnitGetProperty(effect->unit, kAudioUnitProperty_ClassInfo, kAudioUnitScope_Global, 0, &state,
                                     &size) != noErr || state == NULL) {
                return 0u;
            }
            NSData *encoded = [NSPropertyListSerialization dataWithPropertyList:(__bridge_transfer id)state
                                                                         format:NSPropertyListBinaryFormat_v1_0
                                                                        options:0
                                                                          error:NULL];
            if (out != NULL && cap >= encoded.length) {
                memcpy(out, encoded.bytes, encoded.length);
            }
            return encoded.length;
        }
    }
}

uint32_t bh_mac_fx_restore_state(uint64_t handle, const uint8_t *state, size_t length) {
    @autoreleasepool {
        BhMacEffectUnit *effect = bh_mac_lookup(handle, BhMacEffectUnit.class);
        @synchronized(effect) {
            if (effect == nil || effect->closed || state == NULL || length == 0u) {
                return 0u;
            }
            if (effect->unit == NULL) {
                const BobsAudioFilterVtable *table = effect->library->exported.audio_filter;
                return table->restore_state != NULL ? table->restore_state(effect->filter, state, length) : 0u;
            }
            id decoded = [NSPropertyListSerialization propertyListWithData:[NSData dataWithBytes:state length:length]
                                                                   options:NSPropertyListImmutable
                                                                    format:NULL
                                                                     error:NULL];
            if (![decoded isKindOfClass:NSDictionary.class]) {
                return 0u;
            }
            CFPropertyListRef list = (__bridge CFPropertyListRef)decoded;
            return AudioUnitSetProperty(effect->unit, kAudioUnitProperty_ClassInfo, kAudioUnitScope_Global, 0, &list,
                                        sizeof(list)) == noErr ? 1u : 0u;
        }
    }
}

void bh_mac_fx_close(uint64_t handle) {
    @autoreleasepool {
        [(BhMacEffectUnit *)bh_mac_claim(handle, BhMacEffectUnit.class) close];
    }
}

void bh_mac_fx_close_all(void) {
    for (BhMacEffectUnit *effect in bh_mac_objects(BhMacEffectUnit.class)) {
        bh_mac_fx_close(effect->handle);
    }
}
