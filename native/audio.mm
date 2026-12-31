// Local listening: the first two channels of the output sound on a sound device of the Mac (AUHAL, any device rate).
#import "fvmac.h"
#import <AudioToolbox/AudioToolbox.h>
#import <CoreAudio/CoreAudio.h>
#include <atomic>
#include <memory>

static NSString* text(AudioObjectID id, AudioObjectPropertySelector what) {
    AudioObjectPropertyAddress a = {what, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    CFStringRef s = nullptr;
    UInt32 n = sizeof s;
    return AudioObjectGetPropertyData(id, &a, 0, nullptr, &n, &s) == noErr && s ? CFBridgingRelease(s) : @"";
}
static NSArray<NSNumber*>* outputs(void) {
    AudioObjectPropertyAddress a = {kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    UInt32 n = 0;
    AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &a, 0, nullptr, &n);
    std::unique_ptr<AudioObjectID[]> ids(new AudioObjectID[n / sizeof(AudioObjectID) + 1]);
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, 0, nullptr, &n, ids.get()) != noErr) return @[];
    AudioObjectID def = 0;
    UInt32 dn = sizeof def;
    a.mSelector = kAudioHardwarePropertyDefaultOutputDevice;
    AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, 0, nullptr, &dn, &def);
    NSMutableArray* list = [NSMutableArray array];
    for (UInt32 i = 0; i < n / sizeof(AudioObjectID); ++i) {
        AudioObjectPropertyAddress s = {kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain};
        UInt32 streams = 0;
        if (AudioObjectGetPropertyDataSize(ids[i], &s, 0, nullptr, &streams) != noErr || !streams) continue;
        if (ids[i] == def) [list insertObject:@(ids[i]) atIndex:0]; else [list addObject:@(ids[i])];
    }
    return list;
}
FV char* fv_audio_devices(void) { // [{id, name}], the default one first
    @autoreleasepool {
        NSMutableArray* list = [NSMutableArray array];
        for (NSNumber* d in outputs()) {
            NSString* uid = text(d.unsignedIntValue, kAudioDevicePropertyDeviceUID);
            if (uid.length) [list addObject:@{@"id": uid, @"name": text(d.unsignedIntValue, kAudioObjectPropertyName)}];
        }
        return fvJson(list);
    }
}

namespace {
struct Monitor {
    static constexpr uint64_t size = 65536; // samples per channel, 1.4 s
    AudioUnit unit = nullptr;
    float ring[size * 2] = {};
    std::atomic<uint64_t> written{0}, read{0};
    bool filling = true; // sound thread only: starts again with 60 ms in hand after it ran empty

    static OSStatus render(void* self, AudioUnitRenderActionFlags*, const AudioTimeStamp*, UInt32, UInt32 n, AudioBufferList* out) {
        auto m = static_cast<Monitor*>(self);
        auto d = static_cast<float*>(out->mBuffers[0].mData);
        const uint64_t w = m->written.load(std::memory_order_acquire);
        uint64_t r = m->read.load(std::memory_order_relaxed);
        if (w - r > 12000) r = w - 2880; // more than 250 ms (the two clocks differ a little): a short skip
        if (m->filling && w - r >= 2880) m->filling = false;
        for (UInt32 i = 0; i < n; ++i) {
            if (m->filling || r >= w) { m->filling = true; d[2 * i] = d[2 * i + 1] = 0; continue; }
            d[2 * i] = m->ring[(r % size) * 2];
            d[2 * i + 1] = m->ring[(r % size) * 2 + 1];
            ++r;
        }
        m->read.store(r, std::memory_order_release);
        return noErr;
    }
};
}
// error: the OSStatus when nullptr comes back
FV void* fv_audio_open(const char* uid, int* error) {
    @autoreleasepool {
        AudioObjectID device = 0;
        for (NSNumber* d in outputs())
            if ([text(d.unsignedIntValue, kAudioDevicePropertyDeviceUID) isEqualToString:@(uid)]) device = d.unsignedIntValue;
        *error = -1;
        if (!device) return nullptr;
        auto m = std::make_unique<Monitor>();
        AudioComponentDescription want = {kAudioUnitType_Output, kAudioUnitSubType_HALOutput, kAudioUnitManufacturer_Apple, 0, 0};
        AudioComponent c = AudioComponentFindNext(nullptr, &want);
        OSStatus e = c ? AudioComponentInstanceNew(c, &m->unit) : -1;
        AudioStreamBasicDescription f = {48000, kAudioFormatLinearPCM, kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, 8, 1, 8, 2, 32, 0};
        AURenderCallbackStruct r = {Monitor::render, m.get()};
        if (!e) e = AudioUnitSetProperty(m->unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device, sizeof device);
        if (!e) e = AudioUnitSetProperty(m->unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &f, sizeof f);
        if (!e) e = AudioUnitSetProperty(m->unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &r, sizeof r);
        if (!e) e = AudioUnitInitialize(m->unit);
        if (!e) e = AudioOutputUnitStart(m->unit);
        if (e) {
            if (m->unit) AudioComponentInstanceDispose(m->unit);
            *error = int(e);
            return nullptr;
        }
        return m.release();
    }
}
FV void fv_audio_write(void* handle, const float* left, const float* right, int n) {
    auto m = static_cast<Monitor*>(handle);
    uint64_t w = m->written.load(std::memory_order_relaxed);
    if (w - m->read.load(std::memory_order_acquire) + n > Monitor::size) return; // the device stands still
    for (int i = 0; i < n; ++i, ++w) {
        m->ring[(w % Monitor::size) * 2] = left[i];
        m->ring[(w % Monitor::size) * 2 + 1] = right[i];
    }
    m->written.store(w, std::memory_order_release);
}
FV void fv_audio_close(void* handle) {
    auto m = static_cast<Monitor*>(handle);
    AudioOutputUnitStop(m->unit);
    AudioUnitUninitialize(m->unit);
    AudioComponentInstanceDispose(m->unit);
    delete m;
}
