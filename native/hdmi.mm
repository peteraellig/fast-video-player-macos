// HDMI / monitor output: the output picture full screen on a second monitor. A window without a frame above everything on that
// monitor, one picture per refresh (CADisplayLink + Metal), UYVY (BT.709 limited) to RGB on the GPU. The monitor is switched to the
// output's frame rate while in use (50 Hz for 50p / 25p / 1080i50) and back when the output closes; if the program ends in any
// other way, macOS switches it back.
#import "fvmac.h"
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <atomic>
#include <deque>
#include <mutex>
#include <vector>

static const char* source = R"(
#include <metal_stdlib>
using namespace metal;
struct V { float4 pos [[position]]; float2 uv; };
vertex V vs(uint id [[vertex_id]]) {
    float2 t = float2((id << 1) & 2, id & 2);
    return {float4(t * float2(2, -2) + float2(-1, 1), 0, 1), t};
}
// the same bytes twice: pairs (chroma, luma) at the full width, and whole UYVY groups at half the width
fragment float4 fs(V i [[stage_in]], texture2d<float> pairs [[texture(0)]], texture2d<float> groups [[texture(1)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float y = 1.16438f * (pairs.sample(s, i.uv).g - 16.0f / 255), u, v;
    float2 c = groups.sample(s, i.uv).rb - 128.0f / 255;
    u = c.x; v = c.y;
    return float4(saturate(float3(y + 1.79274f * v, y - 0.21325f * u - 0.53291f * v, y + 2.11240f * u)), 1);
}
)";

@interface FVScreenWindow : NSWindow
@end
@implementation FVScreenWindow
- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeMainWindow { return NO; }
@end
@interface FVScreenView : NSView
@end
@implementation FVScreenView
- (void)resetCursorRects { // no mouse pointer over the picture
    static NSCursor* none = [[NSCursor alloc] initWithImage:[[NSImage alloc] initWithSize:NSMakeSize(16, 16)] hotSpot:NSZeroPoint];
    [self addCursorRect:self.bounds cursor:none];
}
@end

// A display link with its thread. stop returns after the last tick.
@interface FVClock : NSObject
@property(copy) void (^tick)(void);
- (void)startOn:(NSScreen*)s;
- (void)stop;
@end
@implementation FVClock { CADisplayLink* _link; dispatch_semaphore_t _done; std::atomic<bool> _stop; }
- (void)step:(CADisplayLink*)l { if (!_stop) self.tick(); }
- (void)startOn:(NSScreen*)s {
    _done = dispatch_semaphore_create(0);
    _link = [s displayLinkWithTarget:self selector:@selector(step:)];
    NSThread* t = [[NSThread alloc] initWithBlock:^{
        pthread_setname_np("HDMI refresh");
        [self->_link addToRunLoop:NSRunLoop.currentRunLoop forMode:NSDefaultRunLoopMode];
        while (!self->_stop) @autoreleasepool { [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.1]]; }
        [self->_link invalidate];
        dispatch_semaphore_signal(self->_done);
    }];
    t.qualityOfService = NSQualityOfServiceUserInteractive;
    [t start];
}
- (void)stop { if (_stop.exchange(true)) return; dispatch_semaphore_wait(_done, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)); }
@end

static NSString* nameOf(NSScreen* s) { return s.localizedName; }
static NSScreen* screenOf(CGDirectDisplayID id) {
    for (NSScreen* s in NSScreen.screens) if ([s.deviceDescription[@"NSScreenNumber"] unsignedIntValue] == id) return s;
    return nil;
}
static double hzOf(CGDirectDisplayID id, CGDisplayModeRef m) {
    double hz = CGDisplayModeGetRefreshRate(m);
    if (hz > 0) return hz;
    CVDisplayLinkRef l = nullptr; // built-in screens report 0
    if (CVDisplayLinkCreateWithCGDisplay(id, &l) == kCVReturnSuccess && l) {
        const CVTime t = CVDisplayLinkGetNominalOutputVideoRefreshPeriod(l);
        if (t.timeValue > 0) hz = double(t.timeScale) / double(t.timeValue);
        CVDisplayLinkRelease(l);
    }
    return hz;
}

FV char* fv_screens(void) { // [{id, name, main}]
    @autoreleasepool {
        NSMutableArray* list = [NSMutableArray array];
        for (NSScreen* s in NSScreen.screens) {
            const CGDirectDisplayID d = [s.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
            CGDisplayModeRef m = CGDisplayCopyDisplayMode(d);
            const int w = m ? int(CGDisplayModeGetPixelWidth(m)) : 0, h = m ? int(CGDisplayModeGetPixelHeight(m)) : 0;
            if (m) CGDisplayModeRelease(m);
            CFUUIDRef u = CGDisplayCreateUUIDFromDisplayID(d); // stays the same when the monitors are plugged in again
            NSString* uuid = u ? CFBridgingRelease(CFUUIDCreateString(nullptr, u)) : @(d).stringValue;
            if (u) CFRelease(u);
            [list addObject:@{@"id": uuid, @"display": @(d), @"name": [NSString stringWithFormat:@"%@ (%d×%d%@)", nameOf(s), w, h, CGDisplayIsMain(d) ? @", main" : @""],
                              @"main": @(bool(CGDisplayIsMain(d)))}];
        }
        return fvJson(list);
    }
}

namespace {
constexpr int buffers = 6, maxQueued = 2;
struct Hdmi {
    CGDirectDisplayID display;
    int w, h;
    size_t bytes;
    double hz = 0, target;
    std::string name;
    id<MTLDevice> device;
    id<MTLCommandQueue> queue;
    id<MTLRenderPipelineState> pipe;
    id<MTLBuffer> memory[buffers];
    id<MTLTexture> pairs[buffers], groups[buffers];
    std::mutex lock; // queue, spare, showing
    std::deque<int> waiting;
    std::vector<int> spare;
    int showing = -1;
    std::atomic<int> presented{0}, repeated{0}, dropped{0}, state{0}; // 0 starting, 1 on, 2 the monitor is gone
    std::atomic<bool> closing{false}, grab{false};
    std::atomic<uint32_t> center{0};
    CAMetalLayer* layer;
    NSWindow* window;
    FVClock* clock;
    CGDisplayModeRef before = nullptr;
    id observer;
    id<NSObject> awake;

    void setRefresh() {
        CGDisplayModeRef now = CGDisplayCopyDisplayMode(display);
        if (!now) return;
        hz = hzOf(display, now);
        NSArray* modes = CFBridgingRelease(CGDisplayCopyAllDisplayModes(display, (__bridge CFDictionaryRef)@{(id)kCGDisplayShowDuplicateLowResolutionModes: @YES}));
        CGDisplayModeRef best = nullptr;
        double off = std::abs(hz - target);
        for (id o in modes) {
            auto m = (__bridge CGDisplayModeRef)o;
            if (CGDisplayModeGetPixelWidth(m) != CGDisplayModeGetPixelWidth(now) || CGDisplayModeGetPixelHeight(m) != CGDisplayModeGetPixelHeight(now) ||
                CGDisplayModeGetWidth(m) != CGDisplayModeGetWidth(now) || !CGDisplayModeIsUsableForDesktopGUI(m)) continue;
            const double d = std::abs(CGDisplayModeGetRefreshRate(m) - target);
            if (CGDisplayModeGetRefreshRate(m) > 0 && d < off - 0.005 && d < 1) { best = m; off = d; }
        }
        if (best && CGDisplaySetDisplayMode(display, best, nullptr) == kCGErrorSuccess) {
            before = now;
            hz = CGDisplayModeGetRefreshRate(best);
            return;
        }
        CGDisplayModeRelease(now);
    }
    void draw() {
        int next = -1;
        bool fresh = false;
        {
            std::lock_guard g(lock);
            if (!waiting.empty()) {
                next = waiting.front();
                waiting.pop_front();
                if (showing >= 0) spare.push_back(showing);
                showing = next;
                fresh = true;
            } else next = showing;
        }
        if (next < 0) return;
        // counted only where every refresh should bring a new picture; the layer keeps what it shows
        if (!fresh) { ++repeated; return; }
        @autoreleasepool {
            id<CAMetalDrawable> d = [layer nextDrawable];
            if (!d) return;
            MTLRenderPassDescriptor* pass = [MTLRenderPassDescriptor renderPassDescriptor];
            pass.colorAttachments[0].texture = d.texture;
            pass.colorAttachments[0].loadAction = MTLLoadActionClear;
            pass.colorAttachments[0].storeAction = MTLStoreActionStore;
            const double dw = d.texture.width, dh = d.texture.height, scale = MIN(dw / w, dh / h);
            const double vw = w * scale, vh = h * scale;
            id<MTLCommandBuffer> cmd = [queue commandBuffer];
            id<MTLRenderCommandEncoder> e = [cmd renderCommandEncoderWithDescriptor:pass];
            [e setViewport:(MTLViewport){(dw - vw) / 2, (dh - vh) / 2, vw, vh, 0, 1}];
            [e setRenderPipelineState:pipe];
            [e setFragmentTexture:pairs[next] atIndex:0];
            [e setFragmentTexture:groups[next] atIndex:1];
            [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [e endEncoding];
            id<MTLBuffer> back;
            if (grab) {
                back = [device newBufferWithLength:256 options:MTLResourceStorageModeShared];
                id<MTLBlitCommandEncoder> b = [cmd blitCommandEncoder];
                [b copyFromTexture:d.texture sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(d.texture.width / 2, d.texture.height / 2, 0) sourceSize:MTLSizeMake(1, 1, 1)
                          toBuffer:back destinationOffset:0 destinationBytesPerRow:256 destinationBytesPerImage:256];
                [b endEncoding];
            }
            [cmd presentDrawable:d];
            [cmd commit];
            [cmd waitUntilCompleted]; // then the picture memory is free again
            if (back) { center = *static_cast<uint32_t*>(back.contents); grab = false; }
            ++presented;
        }
    }
    // The refresh clock: CADisplayLink on a thread of its own. (CVDisplayLink kept 60 after the switch to 50 Hz, measured 2026-12-30.)
    void startClock() {
        if (clock) return;
        NSScreen* s = screenOf(display);
        if (!s) return;
        clock = [[FVClock alloc] init];
        clock.tick = ^{ if (!closing) draw(); };
        [clock startOn:s];
    }
    void place() { // main thread    void place() { // main thread
        NSScreen* s = screenOf(display);
        if (!s) { state = 2; [window orderOut:nil]; return; }
        state = 1;
        [window setFrame:s.frame display:YES];
        layer.contentsScale = s.backingScaleFactor;
        layer.drawableSize = CGSizeMake(s.frame.size.width * s.backingScaleFactor, s.frame.size.height * s.backingScaleFactor);
        [window orderFrontRegardless];
    }
    void open() { // main thread
        if (closing) return;
        setRefresh();
        NSScreen* s = screenOf(display);
        window = [[FVScreenWindow alloc] initWithContentRect:s ? s.frame : NSMakeRect(0, 0, 640, 360) styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
        window.releasedWhenClosed = NO;
        window.level = NSScreenSaverWindowLevel; // above the menu bar and the Dock
        window.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorStationary | NSWindowCollectionBehaviorFullScreenAuxiliary | NSWindowCollectionBehaviorIgnoresCycle;
        window.backgroundColor = NSColor.blackColor;
        window.hidesOnDeactivate = NO;
        FVScreenView* v = [[FVScreenView alloc] initWithFrame:window.contentView.bounds];
        layer = [CAMetalLayer layer];
        layer.device = device;
        layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        layer.framebufferOnly = NO;
        layer.maximumDrawableCount = 3;
        layer.displaySyncEnabled = YES;
        layer.backgroundColor = CGColorGetConstantColor(kCGColorBlack);
        v.layer = layer;
        v.wantsLayer = YES;
        window.contentView = v;
        place();
        observer = [NSNotificationCenter.defaultCenter addObserverForName:NSApplicationDidChangeScreenParametersNotification object:nil queue:nil usingBlock:^(NSNotification*) { if (!closing) { place(); [clock stop]; clock = nil; startClock(); } }];
        awake = [NSProcessInfo.processInfo beginActivityWithOptions:NSActivityIdleDisplaySleepDisabled reason:@"HDMI output"];
        startClock();
        fvLog("HDMI %s %.0fx%.0f at %.2f Hz (wanted %.2f)%s", name.c_str(), layer.drawableSize.width, layer.drawableSize.height, hz, target, before ? ", switched" : "");
    }
    void close() { // main thread; deletes itself
        [clock stop];
        if (observer) [NSNotificationCenter.defaultCenter removeObserver:observer];
        if (awake) [NSProcessInfo.processInfo endActivity:awake];
        [window orderOut:nil];
        if (before) { CGDisplaySetDisplayMode(display, before, nullptr); CGDisplayModeRelease(before); }
        delete this;
    }
};
}

FV void* fv_hdmi_open(uint32_t display, const char* name, int w, int h, double targetHz) {
    @autoreleasepool {
        id<MTLDevice> d = CGDirectDisplayCopyCurrentMetalDevice(display) ?: MTLCreateSystemDefaultDevice();
        if (!d) return nullptr;
        NSError* e = nil;
        id<MTLLibrary> lib = [d newLibraryWithSource:@(source) options:nil error:&e];
        MTLRenderPipelineDescriptor* pd = [[MTLRenderPipelineDescriptor alloc] init];
        pd.vertexFunction = [lib newFunctionWithName:@"vs"];
        pd.fragmentFunction = [lib newFunctionWithName:@"fs"];
        pd.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        id<MTLRenderPipelineState> pipe = lib ? [d newRenderPipelineStateWithDescriptor:pd error:&e] : nil;
        if (!pipe) { fvLog("HDMI: %s", e.localizedDescription.UTF8String); return nullptr; }
        auto o = new Hdmi;
        o->display = display; o->w = w; o->h = h; o->bytes = size_t(w) * h * 2; o->target = targetHz; o->name = name;
        o->device = d; o->pipe = pipe; o->queue = [d newCommandQueue];
        for (int i = 0; i < buffers; ++i) {
            o->memory[i] = [d newBufferWithLength:o->bytes options:MTLResourceStorageModeShared];
            MTLTextureDescriptor* t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG8Unorm width:w height:h mipmapped:NO];
            t.storageMode = MTLStorageModeShared;
            t.usage = MTLTextureUsageShaderRead;
            o->pairs[i] = [o->memory[i] newTextureWithDescriptor:t offset:0 bytesPerRow:w * 2];
            t.pixelFormat = MTLPixelFormatRGBA8Unorm;
            t.width = w / 2;
            o->groups[i] = [o->memory[i] newTextureWithDescriptor:t offset:0 bytesPerRow:w * 2];
            o->spare.push_back(i);
        }
        fvMain(^{ o->open(); });
        return o;
    }
}
// Output thread: copied; the oldest waiting picture is dropped when the monitor is behind.
FV void fv_hdmi_send(void* handle, const void* picture) {
    auto o = static_cast<Hdmi*>(handle);
    int i;
    {
        std::lock_guard g(o->lock);
        if (!o->spare.empty()) { i = o->spare.back(); o->spare.pop_back(); }
        else if (!o->waiting.empty()) { i = o->waiting.front(); o->waiting.pop_front(); ++o->dropped; }
        else return;
    }
    memcpy(o->memory[i].contents, picture, o->bytes);
    std::lock_guard g(o->lock);
    o->waiting.push_back(i);
    while (o->waiting.size() > maxQueued) { o->spare.push_back(o->waiting.front()); o->waiting.pop_front(); ++o->dropped; }
}
FV void fv_hdmi_status(void* handle, int* state, double* hz, int* presented, int* repeated, int* dropped) {
    auto o = static_cast<Hdmi*>(handle);
    *state = o->state; *hz = o->hz; *presented = o->presented; *repeated = o->repeated; *dropped = o->dropped;
}
FV uint32_t fv_hdmi_center(void* handle) { // tests: the pixel in the middle of the next picture drawn (B G R)
    auto o = static_cast<Hdmi*>(handle);
    o->grab = true;
    for (int i = 0; i < 100 && o->grab; ++i) usleep(5000);
    return o->center;
}
FV void fv_hdmi_close(void* handle) {
    auto o = static_cast<Hdmi*>(handle);
    o->closing = true;
    fvMain(^{ o->close(); });
}
