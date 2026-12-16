// AudioServerPlugIn device and HAL interface adapted from Telemic v0.8.1
// (c) 2026 Ning Kuang. See LICENSE-Telemic.txt for the MIT license.
// Local transport, buffering and device identity are specific to MicRelay.

#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreAudio/AudioHardware.h> // selector constants only, no client HAL calls
#include <arpa/inet.h>
#include <mach/mach_time.h>
#include <math.h>
#include <errno.h>
#include <netinet/in.h>
#include <os/log.h>
#include <pthread.h>
#include <stdatomic.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

#pragma mark - Constants

enum {
    kObjectID_PlugIn = kAudioObjectPlugInObject,
    kObjectID_Device = 2,
    kObjectID_Stream = 3,
};

#define kDeviceName         "Mac Mic Relay"
#define kManufacturer       "Mac Mic Relay"
#define kDeviceUID          "com.ichen27.MicRelay.input"
#define kModelUID           "com.ichen27.MicRelay.model"
#define kSampleRate         48000.0
#define kZeroPeriod         16384u
#define kLoopbackPort       49386
#define kPacketFrames       480u
#define kPacketBytes        (4u + kPacketFrames * sizeof(float))
#define kRingPackets        16u
#define kRingFrames         (kRingPackets * kPacketFrames)
#define kPrebufferFrames    (3u * kPacketFrames)
#define kMaxLatencyFrames   (7u * kPacketFrames)

static os_log_t gLog;
static _Atomic UInt32 gRefCount;
static _Atomic UInt32 gIOCount;
static _Atomic UInt64 gAnchorHostTime;
static pthread_mutex_t gIOMutex = PTHREAD_MUTEX_INITIALIZER;
static Float64 gTicksPerFrame;
static UInt64 gStaleTicks;

// One socket thread produces full packets. Only HAL's read callback consumes
// samples. Publish slot contents before moving the corresponding cursor.
typedef struct {
    UInt64 arrival;
    UInt64 generation;
    float samples[kPacketFrames];
} Block;
static Block gRing[kRingPackets];
static _Atomic UInt64 gWritePos, gReadPos, gGeneration;
static bool gPlaying;
static double gFraction;
static pthread_t gReceiver;

static Block* Slot(UInt64 position) {
    return &gRing[(position / kPacketFrames) % kRingPackets];
}

// Only called on the non-realtime receiver thread. No packets are retained
// while the device is idle. The generation also identifies late writes from
// a previous start/stop cycle.
static void AcceptPacket(const uint8_t* bytes, size_t size, UInt64 now) {
    if (size != kPacketBytes || memcmp(bytes, "MRL1", 4) != 0) return;
    UInt64 session = atomic_load(&gGeneration);
    if (atomic_load(&gIOCount) == 0) return;
    UInt64 w = atomic_load_explicit(&gWritePos, memory_order_relaxed);
    UInt64 r = atomic_load_explicit(&gReadPos, memory_order_acquire);
    if (w - r + kPacketFrames > kRingFrames) return; // never overwrite the consumer
    Block* slot = Slot(w);
    slot->generation = session;
    slot->arrival = now;
    memcpy(slot->samples, bytes + 4, sizeof slot->samples);
    for (size_t i = 0; i < kPacketFrames; i++) {
        float v = slot->samples[i];
        slot->samples[i] = !isfinite(v) ? 0.f : v < -1.f ? -1.f : v > 1.f ? 1.f : v;
    }
    atomic_store_explicit(&gWritePos, w + kPacketFrames, memory_order_release);
}

static float Sample(UInt64 position) {
    return Slot(position)->samples[position % kPacketFrames];
}

// Real-time callback: no locks, logging, I/O or allocation. Drop partial
// prebuffers as well as complete stale packets after a timeout or sleep.
static void RingRead(float* dst, UInt32 frames, UInt64 now) {
    UInt64 w = atomic_load_explicit(&gWritePos, memory_order_acquire);
    UInt64 r = atomic_load_explicit(&gReadPos, memory_order_relaxed);
    UInt64 session = atomic_load(&gGeneration);
    while (r < w) {
        Block* slot = Slot(r);
        if (slot->generation == session &&
            (now < slot->arrival || now - slot->arrival <= gStaleTicks)) break;
        r += kPacketFrames - r % kPacketFrames;
        gPlaying = false;
    }
    // Normally 30 ms, with enough headroom for callbacks larger than 1024 frames.
    UInt64 target = frames > 1024 ? (UInt64)frames + kPacketFrames : kPrebufferFrames;
    if (w - r > kMaxLatencyFrames && w - r > target) r = w - target;
    if (!gPlaying && w - r >= target) {
        gFraction = 0;
        gPlaying = true;
    }

    // Correct sustained clock skew gently when outside the 15–45 ms band.
    // In the normal range we preserve samples exactly.
    UInt64 fill = w - r;
    double rate = fill > target + 720 ? 1.001 : fill + 720 < target ? 0.999 : 1.0;
    UInt32 i = 0;
    if (gPlaying) {
        while (i < frames && r < w) {
            float a = Sample(r);
            float b = r + 1 < w ? Sample(r + 1) : a;
            dst[i++] = a + (float)gFraction * (b - a);
            gFraction += rate;
            UInt64 step = (UInt64)gFraction;
            r += step;
            gFraction -= step;
        }
        if (r >= w) {
            r = w;
            gPlaying = false;
        }
    }
    for (; i < frames; i++) dst[i] = 0;
    atomic_store_explicit(&gReadPos, r, memory_order_release);
}

#pragma mark - Loopback receiver

static bool ReceiveOne(int s) {
    uint8_t packet[kPacketBytes + 1]; // reject truncated oversized datagrams
    struct sockaddr_in source = {0};
    socklen_t length = sizeof source;
    ssize_t n = recvfrom(s, packet, sizeof packet, 0, (struct sockaddr*)&source, &length);
    if (n < 0) return errno == EINTR;
    if (source.sin_addr.s_addr == htonl(INADDR_LOOPBACK))
        AcceptPacket(packet, (size_t)n, mach_continuous_time());
    return true;
}

static void* ReceiverMain(void* arg) {
    (void)arg;
    struct sockaddr_in addr = {0};
    addr.sin_len = sizeof addr;
    addr.sin_family = AF_INET;
    addr.sin_port = htons(kLoopbackPort);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    while (true) {
        int s = socket(AF_INET, SOCK_DGRAM, 0);
        if (s < 0 || bind(s, (struct sockaddr*)&addr, sizeof addr) != 0) {
            os_log_error(gLog, "Loopback port %d unavailable, retrying", kLoopbackPort);
            if (s >= 0) close(s);
            sleep(5);
            continue;
        }
        while (ReceiveOne(s)) {}
        close(s);
        sleep(1);
    }
    return NULL;
}

#pragma mark - Formats

static AudioStreamBasicDescription StreamFormat(void) {
    AudioStreamBasicDescription f = {0};
    f.mSampleRate = kSampleRate;
    f.mFormatID = kAudioFormatLinearPCM;
    f.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
    f.mBytesPerPacket = 4;
    f.mFramesPerPacket = 1;
    f.mBytesPerFrame = 4;
    f.mChannelsPerFrame = 1;
    f.mBitsPerChannel = 32;
    return f;
}

#pragma mark - Property access

#define RET_VALUE(T, val) do { \
    if (outData) { \
        if (inDataSize < sizeof(T)) return kAudioHardwareBadPropertySizeError; \
        *(T*)outData = (val); \
    } \
    *outSize = sizeof(T); \
    return kAudioHardwareNoError; \
} while (0)

#define RET_IDS(arr, count) do { \
    UInt32 n_ = (count); \
    if (outData) { \
        UInt32 cap_ = inDataSize / sizeof(AudioObjectID); \
        if (cap_ < n_) n_ = cap_; \
        if (n_) memcpy(outData, (arr), n_ * sizeof(AudioObjectID)); \
    } \
    *outSize = n_ * sizeof(AudioObjectID); \
    return kAudioHardwareNoError; \
} while (0)

// outData == NULL means "size only".
static OSStatus Prop(AudioObjectID obj, const AudioObjectPropertyAddress* a,
                     UInt32 qSize, const void* qData,
                     UInt32 inDataSize, UInt32* outSize, void* outData) {
    static const AudioObjectID kDeviceList[] = { kObjectID_Device };
    static const AudioObjectID kStreamList[] = { kObjectID_Stream };
    static const AudioObjectID kNone[] = { 0 };

    switch (obj) {
    case kObjectID_PlugIn:
        switch (a->mSelector) {
        case kAudioObjectPropertyBaseClass:   RET_VALUE(AudioClassID, kAudioObjectClassID);
        case kAudioObjectPropertyClass:       RET_VALUE(AudioClassID, kAudioPlugInClassID);
        case kAudioObjectPropertyOwner:       RET_VALUE(AudioObjectID, kAudioObjectUnknown);
        case kAudioObjectPropertyManufacturer: RET_VALUE(CFStringRef, CFSTR(kManufacturer));
        case kAudioObjectPropertyOwnedObjects:
        case kAudioPlugInPropertyDeviceList:  RET_IDS(kDeviceList, 1);
        case kAudioPlugInPropertyTranslateUIDToDevice: {
            AudioObjectID found = kAudioObjectUnknown;
            if (outData) {
                if (qSize != sizeof(CFStringRef) || qData == NULL) return kAudioHardwareBadPropertySizeError;
                CFStringRef uid = *(const CFStringRef*)qData;
                if (uid && CFStringCompare(uid, CFSTR(kDeviceUID), 0) == kCFCompareEqualTo) found = kObjectID_Device;
            }
            RET_VALUE(AudioObjectID, found);
        }
        case kAudioPlugInPropertyResourceBundle: RET_VALUE(CFStringRef, CFSTR(""));
        }
        break;

    case kObjectID_Device: {
        bool inputOrGlobal = a->mScope != kAudioObjectPropertyScopeOutput;
        switch (a->mSelector) {
        case kAudioObjectPropertyBaseClass:   RET_VALUE(AudioClassID, kAudioObjectClassID);
        case kAudioObjectPropertyClass:       RET_VALUE(AudioClassID, kAudioDeviceClassID);
        case kAudioObjectPropertyOwner:       RET_VALUE(AudioObjectID, kObjectID_PlugIn);
        case kAudioObjectPropertyName:        RET_VALUE(CFStringRef, CFSTR(kDeviceName));
        case kAudioObjectPropertyManufacturer: RET_VALUE(CFStringRef, CFSTR(kManufacturer));
        case kAudioObjectPropertyOwnedObjects:
        case kAudioDevicePropertyStreams:
            if (inputOrGlobal) RET_IDS(kStreamList, 1);
            RET_IDS(kNone, 0);
        case kAudioObjectPropertyControlList: RET_IDS(kNone, 0);
        case kAudioDevicePropertyDeviceUID:   RET_VALUE(CFStringRef, CFSTR(kDeviceUID));
        case kAudioDevicePropertyModelUID:    RET_VALUE(CFStringRef, CFSTR(kModelUID));
        case kAudioDevicePropertyTransportType: RET_VALUE(UInt32, kAudioDeviceTransportTypeVirtual);
        case kAudioDevicePropertyRelatedDevices: RET_IDS(kDeviceList, 1);
        case kAudioDevicePropertyClockDomain: RET_VALUE(UInt32, 0);
        case kAudioDevicePropertyDeviceIsAlive: RET_VALUE(UInt32, 1);
        case kAudioDevicePropertyDeviceIsRunningSomewhere:
        case kAudioDevicePropertyDeviceIsRunning: RET_VALUE(UInt32, gIOCount > 0 ? 1 : 0);
        case kAudioDevicePropertyDeviceCanBeDefaultDevice: RET_VALUE(UInt32, a->mScope == kAudioObjectPropertyScopeInput ? 1 : 0);
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice: RET_VALUE(UInt32, 0);
        case kAudioDevicePropertyLatency:     RET_VALUE(UInt32, 0);
        case kAudioDevicePropertySafetyOffset: RET_VALUE(UInt32, 0);
        case kAudioDevicePropertyNominalSampleRate: RET_VALUE(Float64, kSampleRate);
        case kAudioDevicePropertyAvailableNominalSampleRates: {
            AudioValueRange r = { kSampleRate, kSampleRate };
            RET_VALUE(AudioValueRange, r);
        }
        case kAudioDevicePropertyIsHidden:    RET_VALUE(UInt32, 0);
        case kAudioDevicePropertyZeroTimeStampPeriod: RET_VALUE(UInt32, kZeroPeriod);
        case kAudioDevicePropertyPreferredChannelsForStereo: {
            if (outData) {
                if (inDataSize < 2 * sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
                ((UInt32*)outData)[0] = 1;
                ((UInt32*)outData)[1] = 1;
            }
            *outSize = 2 * sizeof(UInt32);
            return kAudioHardwareNoError;
        }
        }
        break;
    }

    case kObjectID_Stream:
        switch (a->mSelector) {
        case kAudioObjectPropertyBaseClass:   RET_VALUE(AudioClassID, kAudioObjectClassID);
        case kAudioObjectPropertyClass:       RET_VALUE(AudioClassID, kAudioStreamClassID);
        case kAudioObjectPropertyOwner:       RET_VALUE(AudioObjectID, kObjectID_Device);
        case kAudioObjectPropertyOwnedObjects: RET_IDS(kNone, 0);
        case kAudioStreamPropertyIsActive:    RET_VALUE(UInt32, 1);
        case kAudioStreamPropertyDirection:   RET_VALUE(UInt32, 1);   // 1 = input
        case kAudioStreamPropertyTerminalType: RET_VALUE(UInt32, kAudioStreamTerminalTypeMicrophone);
        case kAudioStreamPropertyStartingChannel: RET_VALUE(UInt32, 1);
        case kAudioStreamPropertyLatency:     RET_VALUE(UInt32, 0);
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat:
            RET_VALUE(AudioStreamBasicDescription, StreamFormat());
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats: {
            AudioStreamRangedDescription d;
            d.mFormat = StreamFormat();
            d.mSampleRateRange.mMinimum = kSampleRate;
            d.mSampleRateRange.mMaximum = kSampleRate;
            RET_VALUE(AudioStreamRangedDescription, d);
        }
        }
        break;
    }
    return kAudioHardwareUnknownPropertyError;
}

#pragma mark - Driver interface

static HRESULT QueryInterface(void* drv, REFIID uuid, LPVOID* out);
static ULONG AddRef(void* drv);
static ULONG Release(void* drv);
static OSStatus Initialize(AudioServerPlugInDriverRef drv, AudioServerPlugInHostRef host);
static OSStatus CreateDevice(AudioServerPlugInDriverRef drv, CFDictionaryRef desc, const AudioServerPlugInClientInfo* ci, AudioObjectID* outID);
static OSStatus DestroyDevice(AudioServerPlugInDriverRef drv, AudioObjectID dev);
static OSStatus AddDeviceClient(AudioServerPlugInDriverRef drv, AudioObjectID dev, const AudioServerPlugInClientInfo* ci);
static OSStatus RemoveDeviceClient(AudioServerPlugInDriverRef drv, AudioObjectID dev, const AudioServerPlugInClientInfo* ci);
static OSStatus PerformConfigChange(AudioServerPlugInDriverRef drv, AudioObjectID dev, UInt64 action, void* info);
static OSStatus AbortConfigChange(AudioServerPlugInDriverRef drv, AudioObjectID dev, UInt64 action, void* info);
static Boolean HasProperty(AudioServerPlugInDriverRef drv, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress* a);
static OSStatus IsPropertySettable(AudioServerPlugInDriverRef drv, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress* a, Boolean* out);
static OSStatus GetPropertyDataSize(AudioServerPlugInDriverRef drv, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress* a, UInt32 qSize, const void* qData, UInt32* outSize);
static OSStatus GetPropertyData(AudioServerPlugInDriverRef drv, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress* a, UInt32 qSize, const void* qData, UInt32 inSize, UInt32* outSize, void* outData);
static OSStatus SetPropertyData(AudioServerPlugInDriverRef drv, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress* a, UInt32 qSize, const void* qData, UInt32 inSize, const void* inData);
static OSStatus StartIO(AudioServerPlugInDriverRef drv, AudioObjectID dev, UInt32 client);
static OSStatus StopIO(AudioServerPlugInDriverRef drv, AudioObjectID dev, UInt32 client);
static OSStatus GetZeroTimeStamp(AudioServerPlugInDriverRef drv, AudioObjectID dev, UInt32 client, Float64* outSample, UInt64* outHost, UInt64* outSeed);
static OSStatus WillDoIOOperation(AudioServerPlugInDriverRef drv, AudioObjectID dev, UInt32 client, UInt32 op, Boolean* outWill, Boolean* outInPlace);
static OSStatus BeginIOOperation(AudioServerPlugInDriverRef drv, AudioObjectID dev, UInt32 client, UInt32 op, UInt32 frames, const AudioServerPlugInIOCycleInfo* cycle);
static OSStatus DoIOOperation(AudioServerPlugInDriverRef drv, AudioObjectID dev, AudioObjectID stream, UInt32 client, UInt32 op, UInt32 frames, const AudioServerPlugInIOCycleInfo* cycle, void* mainBuf, void* secondaryBuf);
static OSStatus EndIOOperation(AudioServerPlugInDriverRef drv, AudioObjectID dev, UInt32 client, UInt32 op, UInt32 frames, const AudioServerPlugInIOCycleInfo* cycle);

static AudioServerPlugInDriverInterface gInterface = {
    NULL,
    QueryInterface, AddRef, Release,
    Initialize, CreateDevice, DestroyDevice,
    AddDeviceClient, RemoveDeviceClient,
    PerformConfigChange, AbortConfigChange,
    HasProperty, IsPropertySettable, GetPropertyDataSize, GetPropertyData, SetPropertyData,
    StartIO, StopIO, GetZeroTimeStamp,
    WillDoIOOperation, BeginIOOperation, DoIOOperation, EndIOOperation,
};
static AudioServerPlugInDriverInterface* gInterfacePtr = &gInterface;
static AudioServerPlugInDriverRef gDriverRef = &gInterfacePtr;

// Factory named in Info.plist (CFPlugInFactories).
__attribute__((visibility("default")))
void* MicRelay_Create(CFAllocatorRef allocator, CFUUIDRef requestedType) {
    (void)allocator;
    if (CFEqual(requestedType, kAudioServerPlugInTypeUUID)) return gDriverRef;
    return NULL;
}

static HRESULT QueryInterface(void* drv, REFIID uuid, LPVOID* out) {
    if (drv != gDriverRef || out == NULL) return kAudioHardwareBadObjectError;
    CFUUIDRef req = CFUUIDCreateFromUUIDBytes(NULL, uuid);
    HRESULT r = E_NOINTERFACE;
    if (CFEqual(req, IUnknownUUID) || CFEqual(req, kAudioServerPlugInDriverInterfaceUUID)) {
        gRefCount++;
        *out = gDriverRef;
        r = S_OK;
    }
    CFRelease(req);
    return r;
}

static ULONG AddRef(void* drv) { (void)drv; return ++gRefCount; }
static ULONG Release(void* drv) { (void)drv; if (gRefCount) gRefCount--; return gRefCount; }

static OSStatus Initialize(AudioServerPlugInDriverRef drv, AudioServerPlugInHostRef host) {
    (void)drv;
    gLog = os_log_create("com.ichen27.MicRelay.driver", "driver");
    (void)host;
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    Float64 hostTicksPerSecond = 1e9 * (Float64)tb.denom / (Float64)tb.numer;
    gTicksPerFrame = hostTicksPerSecond / kSampleRate;
    gStaleTicks = (UInt64)(hostTicksPerSecond * 0.100);
    if (pthread_create(&gReceiver, NULL, ReceiverMain, NULL) != 0)
        return kAudioHardwareUnspecifiedError;
    pthread_detach(gReceiver);
    return kAudioHardwareNoError;
}

static OSStatus CreateDevice(AudioServerPlugInDriverRef d, CFDictionaryRef desc, const AudioServerPlugInClientInfo* ci, AudioObjectID* outID) {
    (void)d; (void)desc; (void)ci; (void)outID;
    return kAudioHardwareUnsupportedOperationError;
}
static OSStatus DestroyDevice(AudioServerPlugInDriverRef d, AudioObjectID dev) {
    (void)d; (void)dev;
    return kAudioHardwareUnsupportedOperationError;
}
static OSStatus AddDeviceClient(AudioServerPlugInDriverRef d, AudioObjectID dev, const AudioServerPlugInClientInfo* ci) {
    (void)d; (void)dev; (void)ci; return kAudioHardwareNoError;
}
static OSStatus RemoveDeviceClient(AudioServerPlugInDriverRef d, AudioObjectID dev, const AudioServerPlugInClientInfo* ci) {
    (void)d; (void)dev; (void)ci; return kAudioHardwareNoError;
}
static OSStatus PerformConfigChange(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt64 action, void* info) {
    (void)d; (void)dev; (void)action; (void)info; return kAudioHardwareNoError;
}
static OSStatus AbortConfigChange(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt64 action, void* info) {
    (void)d; (void)dev; (void)action; (void)info; return kAudioHardwareNoError;
}

static Boolean HasProperty(AudioServerPlugInDriverRef d, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress* a) {
    (void)d; (void)pid;
    UInt32 size = 0;
    return Prop(obj, a, 0, NULL, 0, &size, NULL) == kAudioHardwareNoError;
}

static OSStatus IsPropertySettable(AudioServerPlugInDriverRef d, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress* a, Boolean* out) {
    (void)d; (void)pid;
    UInt32 size = 0;
    OSStatus err = Prop(obj, a, 0, NULL, 0, &size, NULL);
    if (err) return err;
    *out = (obj == kObjectID_Device && a->mSelector == kAudioDevicePropertyNominalSampleRate) ||
           (obj == kObjectID_Stream && (a->mSelector == kAudioStreamPropertyVirtualFormat ||
                                        a->mSelector == kAudioStreamPropertyPhysicalFormat));
    return kAudioHardwareNoError;
}

static OSStatus GetPropertyDataSize(AudioServerPlugInDriverRef d, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress* a, UInt32 qSize, const void* qData, UInt32* outSize) {
    (void)d; (void)pid;
    return Prop(obj, a, qSize, qData, 0, outSize, NULL);
}

static OSStatus GetPropertyData(AudioServerPlugInDriverRef d, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress* a, UInt32 qSize, const void* qData, UInt32 inSize, UInt32* outSize, void* outData) {
    (void)d; (void)pid;
    if (outData == NULL) return kAudioHardwareIllegalOperationError;
    return Prop(obj, a, qSize, qData, inSize, outSize, outData);
}

// Only one format exists, so "setting" it to that format is a no-op.
static OSStatus SetPropertyData(AudioServerPlugInDriverRef d, AudioObjectID obj, pid_t pid, const AudioObjectPropertyAddress* a, UInt32 qSize, const void* qData, UInt32 inSize, const void* inData) {
    (void)d; (void)pid; (void)qSize; (void)qData;
    if (inData == NULL || a == NULL) return kAudioHardwareIllegalOperationError;
    if (obj == kObjectID_Device && a->mSelector == kAudioDevicePropertyNominalSampleRate) {
        if (inSize != sizeof(Float64)) return kAudioHardwareBadPropertySizeError;
        return *(const Float64*)inData == kSampleRate ? kAudioHardwareNoError : kAudioDeviceUnsupportedFormatError;
    }
    if (obj == kObjectID_Stream && (a->mSelector == kAudioStreamPropertyVirtualFormat ||
                                    a->mSelector == kAudioStreamPropertyPhysicalFormat)) {
        if (inSize != sizeof(AudioStreamBasicDescription)) return kAudioHardwareBadPropertySizeError;
        const AudioStreamBasicDescription* f = inData;
        return (f->mSampleRate == kSampleRate && f->mChannelsPerFrame == 1 &&
                f->mFormatID == kAudioFormatLinearPCM && f->mBitsPerChannel == 32 &&
                f->mBytesPerFrame == sizeof(float) && f->mBytesPerPacket == sizeof(float) &&
                f->mFramesPerPacket == 1 && (f->mFormatFlags & kAudioFormatFlagIsFloat) &&
                !(f->mFormatFlags & kAudioFormatFlagIsBigEndian))
            ? kAudioHardwareNoError : kAudioDeviceUnsupportedFormatError;
    }
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus StartIO(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt32 client) {
    (void)d; (void)dev; (void)client;
    pthread_mutex_lock(&gIOMutex);
    if (gIOCount == 0) {
        gGeneration++;
        gAnchorHostTime = mach_absolute_time();
        // Start fresh: drop anything queued while nobody was listening.
        atomic_store(&gReadPos, atomic_load(&gWritePos));
        gPlaying = false;
    }
    gIOCount++;
    pthread_mutex_unlock(&gIOMutex);
    return kAudioHardwareNoError;
}

static OSStatus StopIO(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt32 client) {
    (void)d; (void)dev; (void)client;
    pthread_mutex_lock(&gIOMutex);
    if (gIOCount) gIOCount--;
    pthread_mutex_unlock(&gIOMutex);
    return kAudioHardwareNoError;
}

static OSStatus GetZeroTimeStamp(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt32 client, Float64* outSample, UInt64* outHost, UInt64* outSeed) {
    (void)d; (void)dev; (void)client;
    UInt64 now = mach_absolute_time();
    Float64 ticksPerPeriod = gTicksPerFrame * kZeroPeriod;
    UInt64 anchor = atomic_load(&gAnchorHostTime);
    UInt64 periods = now > anchor ? (UInt64)((now - anchor) / ticksPerPeriod) : 0;
    *outSample = (Float64)(periods * kZeroPeriod);
    *outHost = anchor + (UInt64)(periods * ticksPerPeriod);
    *outSeed = atomic_load(&gGeneration);
    return kAudioHardwareNoError;
}

static OSStatus WillDoIOOperation(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt32 client, UInt32 op, Boolean* outWill, Boolean* outInPlace) {
    (void)d; (void)dev; (void)client;
    *outWill = (op == kAudioServerPlugInIOOperationReadInput);
    *outInPlace = true;
    return kAudioHardwareNoError;
}

static OSStatus BeginIOOperation(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt32 client, UInt32 op, UInt32 frames, const AudioServerPlugInIOCycleInfo* cycle) {
    (void)d; (void)dev; (void)client; (void)op; (void)frames; (void)cycle;
    return kAudioHardwareNoError;
}

static OSStatus DoIOOperation(AudioServerPlugInDriverRef d, AudioObjectID dev, AudioObjectID stream, UInt32 client, UInt32 op, UInt32 frames, const AudioServerPlugInIOCycleInfo* cycle, void* mainBuf, void* secondaryBuf) {
    (void)d; (void)dev; (void)stream; (void)client; (void)cycle; (void)secondaryBuf;
    if (op != kAudioServerPlugInIOOperationReadInput || mainBuf == NULL) return kAudioHardwareNoError;
    RingRead(mainBuf, frames, mach_continuous_time());
    return kAudioHardwareNoError;
}

static OSStatus EndIOOperation(AudioServerPlugInDriverRef d, AudioObjectID dev, UInt32 client, UInt32 op, UInt32 frames, const AudioServerPlugInIOCycleInfo* cycle) {
    (void)d; (void)dev; (void)client; (void)op; (void)frames; (void)cycle;
    return kAudioHardwareNoError;
}
