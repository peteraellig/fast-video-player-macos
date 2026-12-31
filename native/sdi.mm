// SDI output on a Blackmagic DeckLink / UltraStudio port: SdiOutput.cs of the Windows version with the DeckLink API of macOS.
// The card's clock paces the output thread (fv_sdi_wait). Device list, names and the lock per port: sdi_out_mac.h.
#import "fvmac.h"
#ifdef SDI_DECKLINK
#include "sdi_out_mac.h"
#include <semaphore>

namespace {
constexpr int poolSize = 6, preroll = 3; // about 3 pictures of delay on the SDI output

std::vector<std::pair<std::string, sdi::Ref<IDeckLink>>> outputs() {
    std::vector<std::pair<std::string, sdi::Ref<IDeckLink>>> list;
    for (auto& d : sdi::devices()) {
        if (!sdi::canPlay(d)) continue;
        std::string base = sdi::deviceName(d), name = base;
        for (int i = 2; std::any_of(list.begin(), list.end(), [&](auto& x) { return x.first == name; }); ++i) name = base + " (" + std::to_string(i) + ")";
        list.emplace_back(name, d);
    }
    return list;
}
sdi::Ref<IDeckLink> find(const std::string& wanted, std::string& name) { // no name chosen yet, or the chosen one is gone: the first
    auto list = outputs();
    for (auto& x : list) if (x.first == wanted) { name = x.first; return x.second; }
    if (list.empty()) return {};
    name = list[0].first;
    return list[0].second;
}

class Out : public IDeckLinkVideoOutputCallback {
    std::atomic<ULONG> refs{1};
public:
    sdi::Ref<IDeckLinkOutput> output;
    std::unique_ptr<sdi::PortLease> lease;
    sdi::ModeInfo mode;
    std::string name;
    struct Slot { sdi::Ref<IDeckLinkMutableVideoFrame> frame; sdi::Ref<IDeckLinkVideoBuffer> bytes; } pool[poolSize];
    int next = 0, channels = 2;
    int64_t scheduled = 0;
    std::vector<int16_t> sound;
    std::counting_semaphore<64> room{poolSize - preroll};
    std::atomic<int> late{0}, dropped{0};
    std::atomic<bool> stopped{false};
    bool running = false;

    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID, LPVOID* r) override { *r = nullptr; return E_NOINTERFACE; }
    ULONG STDMETHODCALLTYPE AddRef() override { return ++refs; }
    ULONG STDMETHODCALLTYPE Release() override { const auto n = --refs; if (!n) delete this; return n; }
    HRESULT STDMETHODCALLTYPE ScheduledFrameCompleted(IDeckLinkVideoFrame*, BMDOutputFrameCompletionResult r) override {
        if (r == bmdOutputFrameDisplayedLate) ++late;
        else if (r == bmdOutputFrameDropped) ++dropped;
        if (r != bmdOutputFrameFlushed) room.release();
        return S_OK;
    }
    HRESULT STDMETHODCALLTYPE ScheduledPlaybackHasStopped() override { stopped = true; return S_OK; }

    void write(Slot& s, const void* picture) {
        const size_t n = size_t(mode.width) * mode.height * 2;
        void* to = nullptr;
        sdi::check(s.bytes->StartAccess(bmdBufferAccessWrite), "Access SDI frame");
        const HRESULT r = s.bytes->GetBytes(&to);
        if (r == S_OK) {
            if (picture) memcpy(to, picture, n);
            else std::fill_n(static_cast<uint32_t*>(to), n / 4, 0x10801080u);
        }
        s.bytes->EndAccess(bmdBufferAccessWrite);
        sdi::check(r, "Access SDI frame");
    }
    void open(IDeckLink* device, const sdi::Format& f, int wantChannels) {
        sdi::check(device->QueryInterface(IID_IDeckLinkOutput, reinterpret_cast<void**>(&output)), "DeckLink output");
        mode = sdi::pickMode(output, f);
        lease = std::make_unique<sdi::PortLease>(sdi::deviceKey(device, 0), sdi::fullDuplex(device));
        const int most = int(sdi::attribute(device, BMDDeckLinkMaximumAudioChannels, 2));
        channels = most >= wantChannels ? wantChannels : most >= 8 ? 8 : 2;
        if (channels < wantChannels) fvLog("SDI %s: %d of %d sound channels (the card has %d)", name.c_str(), channels, wantChannels, most);
        sound.resize(size_t(channels) * 8192);
        sdi::check(output->EnableVideoOutput(mode.id, bmdVideoOutputFlagDefault), "Enable SDI video (port may be in use)");
        sdi::check(output->EnableAudioOutput(bmdAudioSampleRate48kHz, bmdAudioSampleType16bitInteger, channels, bmdAudioOutputStreamContinuous), "Enable SDI sound");
        for (auto& s : pool) {
            sdi::check(output->CreateVideoFrame(mode.width, mode.height, mode.width * 2, bmdFormat8BitYUV, bmdFrameFlagDefault, &s.frame), "Allocate SDI frame");
            sdi::check(s.frame->QueryInterface(IID_IDeckLinkVideoBuffer, reinterpret_cast<void**>(&s.bytes)), "SDI frame buffer");
            write(s, nullptr);
        }
        sdi::check(output->SetScheduledFrameCompletionCallback(this), "SDI callback");
        for (int i = 0; i < preroll; ++i, ++scheduled)
            sdi::check(output->ScheduleVideoFrame(pool[i].frame, scheduled * mode.rateD, mode.rateD, mode.rateN), "Schedule SDI picture");
        next = preroll;
        output->BeginAudioPreroll();
        uint32_t taken = 0;
        output->ScheduleAudioSamples(sound.data(), uint32_t(sdi::audioPosition(preroll, mode)), 0, 0, &taken);
        output->EndAudioPreroll();
        running = true;
        sdi::check(output->StartScheduledPlayback(0, mode.rateN, 1.0), "Start SDI playback");
    }
    void close() {
        if (!output) return;
        if (running) {
            int64_t at = 0;
            output->StopScheduledPlayback(0, &at, mode.rateN);
            for (int i = 0; i < 100 && !stopped; ++i) usleep(5000);
        }
        output->SetScheduledFrameCompletionCallback(nullptr);
        output->DisableAudioOutput();
        output->DisableVideoOutput();
    }
};
}
FV char* fv_sdi_ports(void) {
    @autoreleasepool {
        NSMutableArray* list = [NSMutableArray array];
        for (auto& x : outputs()) [list addObject:@(x.first.c_str())];
        return fvJson(list);
    }
}
FV int fv_sdi_supports(const char* port, int w, int h, int rateN, int rateD, int interlaced) { // -1 = no device
    std::string name;
    auto d = find(port, name);
    sdi::Ref<IDeckLinkOutput> o;
    if (!d || d->QueryInterface(IID_IDeckLinkOutput, reinterpret_cast<void**>(&o)) != S_OK) return -1;
    try { sdi::pickMode(o, {w, h, rateN, rateD, interlaced != 0}); return 1; } catch (const std::exception&) { return 0; }
}
// text: the port's name, or why it did not work (nullptr comes back)
FV void* fv_sdi_open(const char* port, int w, int h, int rateN, int rateD, int interlaced, int channels, char** text) {
    auto o = new Out;
    try {
        auto d = find(port, o->name);
        if (!d) throw std::runtime_error("no SDI device found");
        o->open(d, {w, h, rateN, rateD, interlaced != 0}, channels);
        *text = strdup(o->name.c_str());
        return o;
    } catch (const std::exception& e) {
        *text = strdup(e.what());
        o->close();
        o->Release();
        return nullptr;
    }
}
FV int fv_sdi_wait(void* handle, int ms) { return static_cast<Out*>(handle)->room.try_acquire_for(std::chrono::milliseconds(ms)); }
FV char* fv_sdi_video(void* handle, const void* picture) { // nullptr = fine, else the reason
    auto o = static_cast<Out*>(handle);
    try {
        auto& s = o->pool[o->next];
        o->next = (o->next + 1) % poolSize;
        o->write(s, picture);
        // fell behind the card (the output thread was held up): on a little ahead of what it shows now
        int64_t now = 0;
        double speed = 0;
        o->output->GetScheduledStreamTime(o->mode.rateN, &now, &speed);
        if (o->scheduled * o->mode.rateD < now + o->mode.rateD) o->scheduled = now / o->mode.rateD + 2;
        sdi::check(o->output->ScheduleVideoFrame(s.frame, o->scheduled * o->mode.rateD, o->mode.rateD, o->mode.rateN), "Schedule SDI picture");
        ++o->scheduled;
        return nullptr;
    } catch (const std::exception& e) { return strdup(e.what()); }
}
FV void fv_sdi_audio(void* handle, const float* planar, int channels, int n) {
    auto o = static_cast<Out*>(handle);
    const int stride = n;
    n = std::min(n, int(o->sound.size()) / o->channels);
    for (int i = 0; i < n; ++i)
        for (int c = 0; c < o->channels; ++c)
            o->sound[size_t(i) * o->channels + c] = c < channels ? int16_t(std::clamp(lrintf(planar[size_t(c) * stride + i] * 32767.0f), -32768L, 32767L)) : 0;
    uint32_t taken = 0;
    o->output->ScheduleAudioSamples(o->sound.data(), uint32_t(n), 0, 0, &taken);
}
FV void fv_sdi_counts(void* handle, int* late, int* dropped) { auto o = static_cast<Out*>(handle); *late = o->late; *dropped = o->dropped; }
FV void fv_sdi_close(void* handle) { auto o = static_cast<Out*>(handle); o->close(); o->Release(); }
#else
FV char* fv_sdi_ports(void) { return fvJson(@[]); }
FV int fv_sdi_supports(const char*, int, int, int, int, int) { return -1; }
FV void* fv_sdi_open(const char*, int, int, int, int, int, int, char** text) { *text = strdup("built without the DeckLink SDK"); return nullptr; }
FV int fv_sdi_wait(void*, int) { return 0; }
FV char* fv_sdi_video(void*, const void*) { return nullptr; }
FV void fv_sdi_audio(void*, const float*, int, int) {}
FV void fv_sdi_counts(void*, int*, int*) {}
FV void fv_sdi_close(void*) {}
#endif
