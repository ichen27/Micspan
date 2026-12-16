// Inspect only the virtual input, never the default device. This opt-in
// integration probe counts samples and zero crossings without saving audio.
#include <CoreAudio/CoreAudio.h>
#include <CoreFoundation/CoreFoundation.h>
#include <stdio.h>
#include <stdint.h>
#include <unistd.h>

static int total = 0, sounding = 0, crossings = 0, silentTail = 0;
static float previous;
static OSStatus readInput(AudioDeviceID id, const AudioTimeStamp *now, const AudioBufferList *data,
                          const AudioTimeStamp *its, AudioBufferList *output,
                          const AudioTimeStamp *ots, void *ctx) {
    if (!data || !data->mNumberBuffers) return noErr;
    const AudioBuffer *buffer = &data->mBuffers[0];
    if (!buffer->mData || buffer->mNumberChannels != 1) return noErr;
    const float *p = buffer->mData;
    for (UInt32 i = 0; i < buffer->mDataByteSize / sizeof(float); i++) {
        total++;
        if (p[i] > 0.05f || p[i] < -0.05f) {
            sounding++;
            silentTail = 0;
        } else {
            silentTail++;
        }
        if (p[i] > 0 && previous <= 0) crossings++;
        previous = p[i];
    }
    return noErr;
}

int main(void) {
    AudioObjectPropertyAddress query = { kAudioHardwarePropertyTranslateUIDToDevice,
        kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    CFStringRef uid = CFSTR("com.ichen27.MicRelay.input");
    AudioDeviceID input = kAudioObjectUnknown;
    UInt32 size = sizeof(input);
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &query, sizeof(uid), &uid, &size, &input)
        || input == kAudioObjectUnknown) {
        fprintf(stderr, "Virtual microphone is missing.\n");
        return 2;
    }
    AudioDeviceIOProcID proc;
    OSStatus err = AudioDeviceCreateIOProcID(input, readInput, NULL, &proc);
    if (err) { fprintf(stderr, "Cannot create reader (%d)\n", (int)err); return 2; }
    err = AudioDeviceStart(input, proc);
    if (err) { fprintf(stderr, "Cannot start reader (%d)\n", (int)err); return 2; }
    puts("Listening for a two-second test tone on the virtual input for 8 seconds.");
    fflush(stdout);
    sleep(8);
    AudioDeviceStop(input, proc);
    AudioDeviceDestroyIOProcID(input, proc);
    printf("Frames %d, above threshold %d, positive crossings %d, final quiet frames %d\n",
           total, sounding, crossings, silentTail);
    return (sounding > 65000 && sounding < 90000 && crossings > 1850 && crossings < 2050 && silentTail >= 12000) ? 0 : 1;
}
