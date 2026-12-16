// Test the same C callbacks as the installed plug-in, without installing a
// device, starting the socket worker, or using the machine's real microphone.
#include "MicRelay.c"
#include <assert.h>
#include <stdio.h>

static void sendBlock(float value, UInt64 tick) {
    uint8_t bytes[kPacketBytes] = "MRL1";
    for (UInt32 i = 0; i < kPacketFrames; i++)
        memcpy(bytes + 4 + i * sizeof value, &value, sizeof value);
    AcceptPacket(bytes, sizeof bytes, tick);
}

static void assertUniform(const float* samples, size_t n, float expected) {
    for (size_t i = 0; i < n; i++) assert(samples[i] == expected);
}

static void checkProperties(void) {
    assert(MicRelay_Create(NULL, kAudioServerPlugInTypeUUID) == gDriverRef);
    assert(MicRelay_Create(NULL, IUnknownUUID) == NULL);
    AudioObjectPropertyAddress addr = {
        kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput, kAudioObjectPropertyElementMain
    };
    AudioObjectID stream = 0;
    UInt32 size = 0;
    assert(!GetPropertyData(gDriverRef, kObjectID_Device, 0, &addr, 0, NULL, sizeof stream, &size, &stream));
    assert(stream == kObjectID_Stream && size == sizeof stream);
    addr.mScope = kAudioObjectPropertyScopeOutput;
    assert(!GetPropertyDataSize(gDriverRef, kObjectID_Device, 0, &addr, 0, NULL, &size));
    assert(size == 0);
    addr.mSelector = kAudioStreamPropertyVirtualFormat;
    addr.mScope = kAudioObjectPropertyScopeGlobal;
    AudioStreamBasicDescription f;
    assert(!GetPropertyData(gDriverRef, kObjectID_Stream, 0, &addr, 0, NULL, sizeof f, &size, &f));
    assert(f.mSampleRate == 48000 && f.mChannelsPerFrame == 1 && f.mBytesPerFrame == 4);
    assert(f.mFormatID == kAudioFormatLinearPCM && (f.mFormatFlags & kAudioFormatFlagIsFloat));
    assert(GetPropertyData(gDriverRef, kObjectID_Stream, 0, &addr, 0, NULL, 1, &size, &f)
           == kAudioHardwareBadPropertySizeError);
    f.mSampleRate = 44100;
    assert(SetPropertyData(gDriverRef, kObjectID_Stream, 0, &addr, 0, NULL, sizeof f, &f)
           == kAudioDeviceUnsupportedFormatError);
}

static void checkAudio(void) {
    gStaleTicks = 100; // fake millisecond clock
    float dst[kPacketFrames];
    sendBlock(1.f, 0);
    assert(gWritePos == 0); // no reader
    assert(!StartIO(gDriverRef, kObjectID_Device, 1));
    uint8_t invalid[kPacketBytes+1] = "MRL1";
    AcceptPacket(invalid, kPacketBytes+1, 0);
    AcceptPacket(invalid, kPacketBytes-1, 0);
    invalid[0] = 'X';
    AcceptPacket(invalid, kPacketBytes, 0);
    assert(gWritePos == 0);
    sendBlock(0.5f, 10);
    sendBlock(0.75f, 20);
    RingRead(dst, kPacketFrames, 20);
    assertUniform(dst, kPacketFrames, 0); // prebuffer
    sendBlock(0.25f, 30);
    RingRead(dst, kPacketFrames, 30);
    assertUniform(dst, kPacketFrames, 0.5f);
    RingRead(dst, kPacketFrames, 40);
    assertUniform(dst, kPacketFrames, 0.75f);
    RingRead(dst, kPacketFrames, 200);
    assertUniform(dst, kPacketFrames, 0); // no stale audio after a stall
    assert(gReadPos == gWritePos);

    sendBlock(0.75f, 210);
    assert(!StopIO(gDriverRef, kObjectID_Device, 1));
    assert(!StartIO(gDriverRef, kObjectID_Device, 2));
    sendBlock(NAN, 220);
    sendBlock(4.f, 230);
    sendBlock(-4.f, 240);
    RingRead(dst, kPacketFrames, 240);
    assertUniform(dst, kPacketFrames, 0);
    RingRead(dst, kPacketFrames, 250);
    assertUniform(dst, kPacketFrames, 1);
    RingRead(dst, kPacketFrames, 260);
    assertUniform(dst, kPacketFrames, -1);
    RingRead(dst, kPacketFrames, 270);
    RingRead(dst, kPacketFrames, 280);
    assertUniform(dst, kPacketFrames, 0);

    for (unsigned i = 0; i < kRingPackets + 10; i++) sendBlock((float)i / 32, 300);
    assert(gWritePos - gReadPos == kRingFrames);
    RingRead(dst, kPacketFrames, 301);
    assertUniform(dst, kPacketFrames, (float)(kRingPackets - 3) / 32);
    assert(gWritePos - gReadPos == kPrebufferFrames - kPacketFrames);
    assert(!StopIO(gDriverRef, kObjectID_Device, 2));
}

// Simulate independent clocks drifting by +/- 625 ppm. Neither should
// eventually induce dropped packets or unbounded delay.
static void checkDrift(int correction) {
    assert(!StartIO(gDriverRef, kObjectID_Device, 3));
    float dst[kPacketFrames + 1];
    sendBlock(0.25f, 0);
    sendBlock(0.25f, 10);
    for (UInt64 i = 2; i < 12002; i++) {
        UInt32 n = (UInt32)(480 + (i % 10 < 3 ? correction : 0));
        sendBlock(0.25f, i * 10);
        RingRead(dst, n, i * 10);
        assertUniform(dst, n, 0.25f);
        assert(gWritePos - gReadPos < kMaxLatencyFrames);
    }
    assert(!StopIO(gDriverRef, kObjectID_Device, 3));
}

static void checkRunning(UInt32 expected) {
    const AudioObjectPropertySelector selectors[] = {
        kAudioDevicePropertyDeviceIsRunningSomewhere, kAudioDevicePropertyDeviceIsRunning
    };
    for (int i = 0; i < 2; i++) {
        AudioObjectPropertyAddress addr = {
            selectors[i], kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
        };
        UInt32 value = 0, size = 0;
        assert(!GetPropertyData(gDriverRef, kObjectID_Device, 0, &addr, 0, NULL, sizeof value, &size, &value));
        assert(size == sizeof value && value == expected);
    }
}

// Actual loopback packets into the driver's HAL read operation. Use an
// ephemeral test port so this never sends audio to a user's installed device.
static void checkInput(void) {
    int tx = socket(AF_INET, SOCK_DGRAM, 0);
    int rx = socket(AF_INET, SOCK_DGRAM, 0);
    assert(tx >= 0 && rx >= 0);
    struct timeval timeout = { .tv_sec = 1 };
    assert(!setsockopt(rx, SOL_SOCKET, SO_RCVTIMEO, &timeout, sizeof timeout));
    struct sockaddr_in addr = {0};
    addr.sin_len = sizeof addr;
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    assert(!bind(rx, (struct sockaddr*)&addr, sizeof addr));
    socklen_t length = sizeof addr;
    assert(!getsockname(rx, (struct sockaddr*)&addr, &length));

    checkRunning(0);
    assert(!StartIO(gDriverRef, kObjectID_Device, 4));
    assert(!StartIO(gDriverRef, kObjectID_Device, 5));
    assert(!StopIO(gDriverRef, kObjectID_Device, 4));
    checkRunning(1);
    gStaleTicks = UINT64_MAX;
    uint8_t packet[kPacketBytes] = "MRL1";
    float input[kPacketFrames], output[kPacketFrames];
    for (unsigned i = 0; i < kPacketFrames; i++)
        input[i] = (float)(0.125 * sin(2.0 * M_PI * 1000.0 * i / kSampleRate));
    memcpy(packet + 4, input, sizeof input);
    for (int i = 0; i < 3; i++) {
        assert(sendto(tx, packet, sizeof packet, 0, (struct sockaddr*)&addr, length) == sizeof packet);
        assert(ReceiveOne(rx));
    }
    assert(!DoIOOperation(gDriverRef, kObjectID_Device, kObjectID_Stream, 5,
                         kAudioServerPlugInIOOperationReadInput, kPacketFrames, NULL, output, NULL));
    for (unsigned i = 0; i < kPacketFrames; i++) assert(input[i] == output[i]);
    assert(!StopIO(gDriverRef, kObjectID_Device, 5));
    checkRunning(0);
    close(tx);
    close(rx);
}

int main(void) {
    checkProperties();
    checkAudio();
    checkDrift(-1);
    checkDrift(1);
    checkInput();
    puts("Driver tests passed (UDP to HAL, active readers, format, packet validation, silence, restart, clipping, backlog, clock drift).");
}
