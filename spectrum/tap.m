// Capture side of the spectrum: a Core Audio process tap (macOS 14.4+) over the
// default output device, downmixed to mono into a lock-free ring buffer.
//
// The shape of this is dictated by the API: you cannot put an IOProc on a tap
// directly, so the tap is wrapped in a private aggregate device whose main
// sub-device is the current output, and the IOProc goes on the aggregate.
#import <Foundation/Foundation.h>
#import <CoreAudio/CoreAudio.h>
#import <CoreAudio/CATapDescription.h>
#import <CoreAudio/AudioHardwareTapping.h>
#import <stdatomic.h>
#include "tap.h"

// 1<<17 mono samples ≈ 2.7s at 48kHz. The reader drains every frame, so this is
// only slack for scheduling hiccups.
#define RING_CAP (1 << 17)
#define RING_MASK (RING_CAP - 1)

static float ring[RING_CAP];
static _Atomic unsigned long ring_w = 0;   // written by the IOProc thread
static _Atomic unsigned long ring_r = 0;   // read by the Go thread
static _Atomic int stale = 0;

static AudioObjectID g_tap = kAudioObjectUnknown;
static AudioObjectID g_agg = kAudioObjectUnknown;
static AudioDeviceIOProcID g_proc = NULL;
static double g_rate = 0;
static UInt32 g_channels = 2;

static AudioObjectPropertyAddress kDefaultOut = {
    kAudioHardwarePropertyDefaultOutputDevice,
    kAudioObjectPropertyScopeGlobal,
    kAudioObjectPropertyElementMain,
};

// Plugging in headphones swaps the default output; the aggregate stays bound to
// the old one and goes permanently silent. Flag it so the Go side can rebuild.
static OSStatus on_default_output_changed(AudioObjectID inObjectID,
                                          UInt32 inNumberAddresses,
                                          const AudioObjectPropertyAddress *inAddresses,
                                          void *inClientData) {
    (void)inObjectID; (void)inNumberAddresses; (void)inAddresses; (void)inClientData;
    atomic_store_explicit(&stale, 1, memory_order_relaxed);
    return noErr;
}

static void push_mono(const float *src, int frames, int channels) {
    unsigned long w = atomic_load_explicit(&ring_w, memory_order_relaxed);
    for (int f = 0; f < frames; f++) {
        float sum = 0;
        for (int c = 0; c < channels; c++) sum += src[f * channels + c];
        ring[w & RING_MASK] = sum / (float)channels;
        w++;
    }
    atomic_store_explicit(&ring_w, w, memory_order_release);
}

static OSStatus io_proc(AudioObjectID inDevice, const AudioTimeStamp *inNow,
                        const AudioBufferList *inInputData, const AudioTimeStamp *inInputTime,
                        AudioBufferList *outOutputData, const AudioTimeStamp *inOutputTime,
                        void *inClientData) {
    (void)inDevice; (void)inNow; (void)inInputTime; (void)outOutputData;
    (void)inOutputTime; (void)inClientData;
    if (!inInputData) return noErr;
    for (UInt32 i = 0; i < inInputData->mNumberBuffers; i++) {
        const AudioBuffer *b = &inInputData->mBuffers[i];
        if (!b->mData || b->mDataByteSize == 0) continue;
        int channels = b->mNumberChannels ? (int)b->mNumberChannels : (int)g_channels;
        int frames = (int)(b->mDataByteSize / sizeof(float)) / channels;
        push_mono((const float *)b->mData, frames, channels);
    }
    return noErr;
}

static NSString *device_uid(AudioObjectID dev) {
    CFStringRef uid = NULL;
    UInt32 sz = sizeof(uid);
    AudioObjectPropertyAddress a = { kAudioDevicePropertyDeviceUID,
                                     kAudioObjectPropertyScopeGlobal,
                                     kAudioObjectPropertyElementMain };
    if (AudioObjectGetPropertyData(dev, &a, 0, NULL, &sz, &uid) != noErr || !uid) return nil;
    return (__bridge_transfer NSString *)uid;
}

int tap_start(void) {
    @autoreleasepool {
        AudioObjectID out = kAudioObjectUnknown;
        UInt32 sz = sizeof(out);
        OSStatus st = AudioObjectGetPropertyData(kAudioObjectSystemObject, &kDefaultOut,
                                                 0, NULL, &sz, &out);
        if (st != noErr) return (int)st;

        NSString *uid = device_uid(out);
        if (!uid) return -1;

        CATapDescription *desc =
            [[CATapDescription alloc] initStereoGlobalTapButExcludeProcesses:@[]];
        desc.name = @"luvus-media-spectrum";
        desc.privateTap = YES;      // does not show up as a system-wide device
        desc.muteBehavior = CATapUnmuted;   // never interfere with what the user hears

        st = AudioHardwareCreateProcessTap(desc, &g_tap);
        if (st != noErr) return (int)st;

        NSDictionary *agg = @{
            @(kAudioAggregateDeviceNameKey): @"luvus media spectrum",
            @(kAudioAggregateDeviceUIDKey): [[NSUUID UUID] UUIDString],
            @(kAudioAggregateDeviceMainSubDeviceKey): uid,
            @(kAudioAggregateDeviceIsPrivateKey): @YES,
            @(kAudioAggregateDeviceIsStackedKey): @NO,
            @(kAudioAggregateDeviceSubDeviceListKey): @[
                @{ @(kAudioSubDeviceUIDKey): uid }
            ],
            @(kAudioAggregateDeviceTapListKey): @[
                @{ @(kAudioSubTapUIDKey): [desc.UUID UUIDString],
                   @(kAudioSubTapDriftCompensationKey): @YES }
            ],
        };
        st = AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)agg, &g_agg);
        if (st != noErr) { tap_stop(); return (int)st; }

        AudioStreamBasicDescription asbd = {0};
        sz = sizeof(asbd);
        AudioObjectPropertyAddress fa = { kAudioTapPropertyFormat,
                                          kAudioObjectPropertyScopeGlobal,
                                          kAudioObjectPropertyElementMain };
        if (AudioObjectGetPropertyData(g_tap, &fa, 0, NULL, &sz, &asbd) == noErr) {
            g_rate = asbd.mSampleRate;
            if (asbd.mChannelsPerFrame) g_channels = asbd.mChannelsPerFrame;
        }
        if (g_rate <= 0) g_rate = 48000;

        st = AudioDeviceCreateIOProcID(g_agg, io_proc, NULL, &g_proc);
        if (st != noErr) { tap_stop(); return (int)st; }
        st = AudioDeviceStart(g_agg, g_proc);
        if (st != noErr) { tap_stop(); return (int)st; }

        AudioObjectAddPropertyListener(kAudioObjectSystemObject, &kDefaultOut,
                                       on_default_output_changed, NULL);
        atomic_store_explicit(&stale, 0, memory_order_relaxed);
        return 0;
    }
}

int tap_read(float *out, int max) {
    unsigned long w = atomic_load_explicit(&ring_w, memory_order_acquire);
    unsigned long r = atomic_load_explicit(&ring_r, memory_order_relaxed);
    unsigned long avail = w - r;
    // Overrun: the reader fell more than a buffer behind. Keep only the newest.
    if (avail > RING_CAP) { r = w - RING_CAP; avail = RING_CAP; }
    int n = avail > (unsigned long)max ? max : (int)avail;
    for (int i = 0; i < n; i++) out[i] = ring[(r + i) & RING_MASK];
    atomic_store_explicit(&ring_r, r + n, memory_order_relaxed);
    return n;
}

double tap_rate(void) { return g_rate; }

int tap_stale(void) { return atomic_load_explicit(&stale, memory_order_relaxed); }

void tap_stop(void) {
    AudioObjectRemovePropertyListener(kAudioObjectSystemObject, &kDefaultOut,
                                      on_default_output_changed, NULL);
    if (g_agg != kAudioObjectUnknown && g_proc) {
        AudioDeviceStop(g_agg, g_proc);
        AudioDeviceDestroyIOProcID(g_agg, g_proc);
        g_proc = NULL;
    }
    if (g_agg != kAudioObjectUnknown) {
        AudioHardwareDestroyAggregateDevice(g_agg);
        g_agg = kAudioObjectUnknown;
    }
    if (g_tap != kAudioObjectUnknown) {
        AudioHardwareDestroyProcessTap(g_tap);
        g_tap = kAudioObjectUnknown;
    }
}
