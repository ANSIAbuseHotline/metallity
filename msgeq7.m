#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreAudio/CoreAudio.h>

#include <stdatomic.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "spectrum.h"
#include "terminal.h"

enum { InputBus = 1, OutputBus = 0, MaximumChannels = 32 };

typedef struct {
    AudioUnit unit;
    UInt32 channels, capacity;
    float *samples;
    BandFilter filters[BandCount];
    BandState *state;
    _Atomic(float) levels[BandCount];
    _Atomic(bool) received;
    _Atomic(OSStatus) renderError;
} Capture;

static const AudioObjectID audioSystem = kAudioObjectSystemObject;

static AudioObjectPropertyAddress property(AudioObjectPropertySelector selector,
                                          AudioObjectPropertyScope scope)
{
    return (AudioObjectPropertyAddress){selector, scope, kAudioObjectPropertyElementMain};
}

static NSArray<NSDictionary *> *inputDevices(void)
{
    AudioObjectPropertyAddress list = property(kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal);
    UInt32 bytes = 0;
    if (AudioObjectGetPropertyDataSize(audioSystem, &list, 0, NULL, &bytes) || !bytes) return @[];
    AudioDeviceID *ids = malloc(bytes);
    if (!ids) return @[];

    NSMutableArray *devices = [NSMutableArray new];
    if (!AudioObjectGetPropertyData(audioSystem, &list, 0, NULL, &bytes, ids)) {
        for (UInt32 i = 0; i < bytes / sizeof(*ids); i++) {
            AudioObjectPropertyAddress streams = property(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput);
            UInt32 streamBytes = 0;
            if (AudioObjectGetPropertyDataSize(ids[i], &streams, 0, NULL, &streamBytes) || !streamBytes) continue;

            AudioObjectPropertyAddress nameKey = property(kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal);
            AudioObjectPropertyAddress uidKey = property(kAudioDevicePropertyDeviceUID, kAudioObjectPropertyScopeGlobal);
            CFStringRef name = NULL, uid = NULL;
            UInt32 size = sizeof(name);
            AudioObjectGetPropertyData(ids[i], &nameKey, 0, NULL, &size, &name);
            size = sizeof(uid);
            AudioObjectGetPropertyData(ids[i], &uidKey, 0, NULL, &size, &uid);
            NSString *displayName = CFBridgingRelease(name) ?: @"Unnamed input";
            NSString *deviceUID = CFBridgingRelease(uid) ?: @"";
            [devices addObject:@{@"id": @(ids[i]), @"name": displayName, @"uid": deviceUID}];
        }
    }
    free(ids);
    return devices;
}

static AudioDeviceID defaultInput(void)
{
    AudioObjectPropertyAddress key = property(kAudioHardwarePropertyDefaultInputDevice, kAudioObjectPropertyScopeGlobal);
    AudioDeviceID device = kAudioObjectUnknown;
    UInt32 size = sizeof(device);
    if (AudioObjectGetPropertyData(audioSystem, &key, 0, NULL, &size, &device)) return kAudioObjectUnknown;
    return device;
}

static BOOL authorizeInput(void)
{
    AVAuthorizationStatus status = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
    if (status == AVAuthorizationStatusAuthorized) return YES;
    if (status != AVAuthorizationStatusNotDetermined) return NO;

    dispatch_semaphore_t finished = dispatch_semaphore_create(0);
    __block BOOL granted = NO;
    [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL allowed) {
        granted = allowed;
        dispatch_semaphore_signal(finished);
    }];
    while (!terminalStopping) {
        if (!dispatch_semaphore_wait(finished, DISPATCH_TIME_NOW)) return granted;
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
    }
    return NO;
}

static OSStatus captureInput(void *context, AudioUnitRenderActionFlags *flags,
                             const AudioTimeStamp *timestamp, UInt32 bus,
                             UInt32 frames, AudioBufferList *unused)
{
    (void)bus;
    (void)unused;
    Capture *capture = context;
    if (frames > capture->capacity) {
        atomic_store_explicit(&capture->renderError, kAudioUnitErr_TooManyFramesToProcess, memory_order_relaxed);
        return noErr;
    }
    AudioBufferList audio = { .mNumberBuffers = 1, .mBuffers = {{
        .mNumberChannels = capture->channels,
        .mDataByteSize = frames * capture->channels * sizeof(float),
        .mData = capture->samples,
    }} };
    OSStatus status = AudioUnitRender(capture->unit, flags, timestamp, InputBus, frames, &audio);
    atomic_store_explicit(&capture->renderError, status, memory_order_relaxed);
    if (status || !frames) return noErr;

    for (size_t band = 0; band < BandCount; band++) {
        if (!capture->filters[band].available) continue;
        double peak = 0;
        for (UInt32 channel = 0; channel < capture->channels; channel++) {
            BandState *state = &capture->state[band * capture->channels + channel];
            for (UInt32 frame = 0; frame < frames; frame++) {
                const float sample = capture->samples[frame * capture->channels + channel];
                bandSample(&capture->filters[band], state, isfinite(sample) ? sample : 0);
            }
            if (state->peak > peak) peak = state->peak;
        }
        atomic_store_explicit(&capture->levels[band], (float)peak, memory_order_relaxed);
    }
    atomic_store_explicit(&capture->received, true, memory_order_release);
    return noErr;
}

static OSStatus startCapture(Capture *capture, AudioDeviceID device)
{
    AudioComponentDescription description = {
        .componentType = kAudioUnitType_Output,
        .componentSubType = kAudioUnitSubType_HALOutput,
        .componentManufacturer = kAudioUnitManufacturer_Apple,
    };
    AudioComponent component = AudioComponentFindNext(NULL, &description);
    if (!component) return kAudioUnitErr_FailedInitialization;
    OSStatus status = AudioComponentInstanceNew(component, &capture->unit);
    if (status) return status;

    UInt32 enabled = 1, disabled = 0;
    status = AudioUnitSetProperty(capture->unit, kAudioOutputUnitProperty_EnableIO,
                                kAudioUnitScope_Input, InputBus, &enabled, sizeof(enabled));
    if (status) return status;
    status = AudioUnitSetProperty(capture->unit, kAudioOutputUnitProperty_EnableIO,
                                kAudioUnitScope_Output, OutputBus, &disabled, sizeof(disabled));
    if (status) return status;
    status = AudioUnitSetProperty(capture->unit, kAudioOutputUnitProperty_CurrentDevice,
                                kAudioUnitScope_Global, 0, &device, sizeof(device));
    if (status) return status;

    AudioStreamBasicDescription hardware = {0};
    UInt32 length = sizeof(hardware);
    status = AudioUnitGetProperty(capture->unit, kAudioUnitProperty_StreamFormat,
                                kAudioUnitScope_Input, InputBus, &hardware, &length);
    if (status) return status;
    if (hardware.mSampleRate <= 0 || !hardware.mChannelsPerFrame ||
        hardware.mChannelsPerFrame > MaximumChannels)
        return kAudioUnitErr_FormatNotSupported;

    capture->channels = hardware.mChannelsPerFrame;
    UInt32 frameBytes = capture->channels * sizeof(float);
    AudioStreamBasicDescription format = {
        .mSampleRate = hardware.mSampleRate,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagsNativeFloatPacked,
        .mBytesPerPacket = frameBytes,
        .mFramesPerPacket = 1,
        .mBytesPerFrame = frameBytes,
        .mChannelsPerFrame = capture->channels,
        .mBitsPerChannel = 32,
    };
    status = AudioUnitSetProperty(capture->unit, kAudioUnitProperty_StreamFormat,
                                kAudioUnitScope_Output, InputBus, &format, sizeof(format));
    if (status) return status;

    AURenderCallbackStruct callback = { captureInput, capture };
    status = AudioUnitSetProperty(capture->unit, kAudioOutputUnitProperty_SetInputCallback,
                                kAudioUnitScope_Global, 0, &callback, sizeof(callback));
    if (status) return status;
    status = AudioUnitInitialize(capture->unit);
    if (status) return status;

    length = sizeof(capture->capacity);
    status = AudioUnitGetProperty(capture->unit, kAudioUnitProperty_MaximumFramesPerSlice,
                                kAudioUnitScope_Global, 0, &capture->capacity, &length);
    if (status) return status;
    if (!capture->capacity || capture->capacity > 65536) return kAudioUnitErr_TooManyFramesToProcess;
    capture->samples = calloc((size_t)capture->capacity * capture->channels, sizeof(float));
    capture->state = calloc(BandCount * capture->channels, sizeof(BandState));
    if (!capture->samples || !capture->state) return kAudioUnitErr_FailedInitialization;
    for (size_t i = 0; i < BandCount; i++) capture->filters[i] = bandFilter(bandFrequency[i], hardware.mSampleRate);
    return AudioOutputUnitStart(capture->unit);
}

static void stopCapture(Capture *capture)
{
    if (capture->unit) {
        AudioOutputUnitStop(capture->unit);
        AudioUnitUninitialize(capture->unit);
        AudioComponentInstanceDispose(capture->unit);
    }
    free(capture->samples);
    free(capture->state);
}

static void draw(const Capture *capture, const char *device)
{
    static const int color[] = {39, 45, 51, 49, 118, 220, 213};
    struct winsize size = terminalSize();
    size_t width = size.ws_col > 17 ? size.ws_col - 17 : 0;
    printf("\033[H\033[2J");
    if (size.ws_row < 9 || size.ws_col < 17) {
        printf("%.*s", size.ws_col - 1, "Enlarge terminal to show all 7 bands");
        fflush(stdout);
        return;
    }
    printf("MSGEQ7  %.*s\r\n", size.ws_col - 9, device);
    for (size_t i = 0; i < BandCount; i++) {
        if (!capture->filters[i].available) {
            printf("%6s  above Nyquist\r\n", bandLabel[i]);
            continue;
        }
        float peak = atomic_load_explicit(&capture->levels[i], memory_order_relaxed);
        double db = fmax(-60, fmin(0, 20 * log10(fmax(peak, 1e-6f))));
        size_t bar = (size_t)lround(width * (db + 60) / 60);
        printf("%6s %4.0f dB \033[38;5;%dm", bandLabel[i], db, color[i]);
        for (size_t j = 0; j < width; j++) putchar(j < bar ? '#' : '.');
        printf("\033[0m\r\n");
    }
    OSStatus error = atomic_load_explicit(&capture->renderError, memory_order_relaxed);
    if (error) printf("Core Audio error %d", (int)error);
    else if (!atomic_load_explicit(&capture->received, memory_order_acquire))
        printf("Waiting for input");
    else printf("Peak dBFS");
    fflush(stdout);
}

static void usage(FILE *stream)
{
    fputs("Usage: msgeq7 [--list-devices | --device NAME_OR_UID | --help]\n", stream);
}

int main(int argc, char **argv)
{
    @autoreleasepool {
        if (argc == 2 && strcmp(argv[1], "--help") == 0) {
            usage(stdout);
            return 0;
        }
        BOOL listing = argc == 2 && strcmp(argv[1], "--list-devices") == 0;
        BOOL selecting = argc == 3 && strcmp(argv[1], "--device") == 0;
        if (argc != 1 && !listing && !selecting) {
            usage(stderr);
            return 2;
        }
        NSArray<NSDictionary *> *devices = inputDevices();
        AudioDeviceID deviceID = defaultInput();
        if (listing) {
            for (NSDictionary *device in devices)
                printf("%s\t%s%s\n", [device[@"name"] UTF8String], [device[@"uid"] UTF8String],
                       [device[@"id"] unsignedIntValue] == deviceID ? "\t(default)" : "");
            return 0;
        }

        NSDictionary *input = nil;
        if (selecting) {
            NSString *query = @(argv[2]);
            for (NSDictionary *device in devices) {
                if ([device[@"uid"] isEqual:query]) {
                    input = device;
                    break;
                }
            }
            if (!input) {
                for (NSDictionary *device in devices) {
                    if (![device[@"name"] isEqual:query]) continue;
                    if (input) {
                        fputs("More than one input has that name. Select its UID from --list-devices.\n", stderr);
                        return 2;
                    }
                    input = device;
                }
            }
        } else {
            for (NSDictionary *device in devices)
                if ([device[@"id"] unsignedIntValue] == deviceID) input = device;
        }
        if (!input) {
            fputs("Audio input unavailable. Run --list-devices to find an input.\n", stderr);
            return 1;
        }
        if (!isatty(STDOUT_FILENO)) {
            fputs("Run the spectrum display in a terminal.\n", stderr);
            return 1;
        }

        terminalSignals();
        if (!authorizeInput()) {
            if (terminalStopping) return 0;
            fputs("Audio input permission is required. Check Microphone in macOS Privacy & Security.\n", stderr);
            return 1;
        }

        Capture capture = {0};
        OSStatus status = startCapture(&capture, [input[@"id"] unsignedIntValue]);
        if (status) {
            fprintf(stderr, "Could not open audio input: Core Audio error %d\n", (int)status);
            stopCapture(&capture);
            return 1;
        }
        fputs("\033[?25l", stdout);
        while (!terminalStopping) {
            draw(&capture, [input[@"name"] UTF8String]);
            terminalPause(33);
        }
        stopCapture(&capture);
        fputs("\033[0m\033[?25h\r\n", stdout);
        return 0;
    }
}
