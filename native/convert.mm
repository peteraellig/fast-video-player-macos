// Pictures -> UYVY 8 bit at the output size, on the GPU (Metal): the counterpart of shaders/planar_uyvy.comp of the Windows
// version (Vulkan). Aspect kept, black bars, tent filter widened by the scale when the picture gets smaller. The source is a
// VideoToolbox picture, read where it is, or planes from a CPU decoder. The result is written straight into the caller's memory.
#import "fvmac.h"
#import <CoreVideo/CoreVideo.h>
#import <Metal/Metal.h>
#include <map>

static const char* source = R"(
#include <metal_stdlib>
using namespace metal;
struct P { uint srcW, srcH, outHalfW, outH, x0, y0, fw, fh, wide, uOff, vOff, cw, ch, sx2, sy2; float mul; uint full, cstep, same; };

struct Planes {   // planes one after the other in a buffer
    const device uchar* b; constant P& p;
    float raw(uint i) const { return (p.wide ? float(((const device ushort*)b)[i]) : float(b[i])) * p.mul; }
    float y(int x, int r) const { return raw(uint(r) * p.srcW + uint(x)); }
    float2 c(int x, int r) const { uint i = (uint(r) * p.cw + uint(x)) * p.cstep; return float2(raw(p.uOff + i), raw(p.vOff + i)); }
};
struct Textures { // VideoToolbox: luma, and U/V pairs
    texture2d<float> t0, t1; constant P& p;
    float y(int x, int r) const { return t0.read(uint2(x, r)).r * p.mul; }
    float2 c(int x, int r) const { return t1.read(uint2(x, r)).rg * p.mul; }
};
template <class S> float luma(S s, constant P& p, int x, int y) { float v = s.y(x, y); return p.full ? 64.0 + v * (876.0 / 1023.0) : v; }
template <class S> float2 chroma(S s, constant P& p, int x, int y) { float2 c = s.c(x, y); return p.full ? 512.0 + (c - 512.0) * (896.0 / 1023.0) : c; }
static uint to8(float v10) { return min(uint(max(v10, 0.0f) * 0.25f + 0.5f), 255u); }

struct Range { int a, b; };
static Range range(float c, float r, int n) {
    int a = max(int(ceil(c - r)), 0), b = min(int(floor(c + r)), n - 1);
    if (a > b) a = b = clamp(int(round(c)), 0, n - 1);
    return {a, b};
}
template <class S> float tapLuma(S s, constant P& p, float cx, float cy, float rx, float ry) {
    Range X = range(cx, rx, p.srcW), Y = range(cy, ry, p.srcH);
    float sum = 0, w = 0;
    for (int y = Y.a; y <= Y.b; y++) {
        float wy = max(0.0f, 1.0f - abs(float(y) - cy) / ry);
        if (wy <= 0) continue;
        for (int x = X.a; x <= X.b; x++) {
            float wx = max(0.0f, 1.0f - abs(float(x) - cx) / rx) * wy;
            if (wx > 0) { sum += luma(s, p, x, y) * wx; w += wx; }
        }
    }
    return w > 0 ? sum / w : 64.0f;
}
template <class S> float2 tapChroma(S s, constant P& p, float cx, float cy, float rx, float ry) {
    Range X = range(cx, rx, p.cw), Y = range(cy, ry, p.ch);
    float2 sum = 0; float w = 0;
    for (int y = Y.a; y <= Y.b; y++) {
        float wy = max(0.0f, 1.0f - abs(float(y) - cy) / ry);
        if (wy <= 0) continue;
        for (int x = X.a; x <= X.b; x++) {
            float wx = max(0.0f, 1.0f - abs(float(x) - cx) / rx) * wy;
            if (wx > 0) { sum += chroma(s, p, x, y) * wx; w += wx; }
        }
    }
    return w > 0 ? sum / w : float2(512.0f);
}
template <class S> uint pixel(S s, constant P& p, uint2 g) {
    uint ox = g.x * 2;
    if (ox < p.x0 || ox >= p.x0 + p.fw || g.y < p.y0 || g.y >= p.y0 + p.fh) return 0x10801080u;   // black bar
    uint lx = ox - p.x0, ly = g.y - p.y0;
    if (p.same) {   // same size: no filter, a chroma row of 4:2:0 serves its two rows
        // (8 bit is cut from the higher depths like the CPU copy does it, no rounding)
        uint2 c = uint2(min(chroma(s, p, int(lx / 2), int(ly >> p.sy2)) * 0.25f + 0.02f, 255.0f));
        uint a = uint(min(luma(s, p, int(lx), int(ly)) * 0.25f + 0.02f, 255.0f)), b = uint(min(luma(s, p, int(lx) + 1, int(ly)) * 0.25f + 0.02f, 255.0f));
        return c.x | (a << 8) | (c.y << 16) | (b << 24);
    }
    float sx = float(p.srcW) / float(p.fw), sy = float(p.srcH) / float(p.fh);
    float rx = max(sx, 1.0f), ry = max(sy, 1.0f), cy = (float(ly) + 0.5f) * sy - 0.5f;
    float ya = tapLuma(s, p, (float(lx) + 0.5f) * sx - 0.5f, cy, rx, ry);
    float yb = tapLuma(s, p, (float(lx + 1) + 0.5f) * sx - 0.5f, cy, rx, ry);
    float csx = sx * 2.0f / float(1u << p.sx2), csy = sy / float(1u << p.sy2);
    float2 c = tapChroma(s, p, (float(lx / 2) + 0.5f) * csx - 0.5f, (float(ly) + 0.5f) * csy - 0.5f, max(csx, 1.0f), max(csy, 1.0f));
    return to8(c.x) | (to8(ya) << 8) | (to8(c.y) << 16) | (to8(yb) << 24);
}
kernel void planes(const device uchar* src [[buffer(0)]], device uint* out [[buffer(1)]], constant P& p [[buffer(2)]], uint2 g [[thread_position_in_grid]]) {
    out[g.y * p.outHalfW + g.x] = pixel(Planes{src, p}, p, g);
}
kernel void textures(texture2d<float> t0 [[texture(0)]], texture2d<float> t1 [[texture(1)]], device uint* out [[buffer(1)]], constant P& p [[buffer(2)]], uint2 g [[thread_position_in_grid]]) {
    out[g.y * p.outHalfW + g.x] = pixel(Textures{t0, t1, p}, p, g);
}
)";

namespace {
struct P { uint32_t srcW, srcH, outHalfW, outH, x0, y0, fw, fh, wide, uOff, vOff, cw, ch, sx2, sy2; float mul; uint32_t full, cstep, same; };
struct Gpu {
    id<MTLDevice> device;
    id<MTLComputePipelineState> planes, textures;
};
struct Converter {
    Gpu* gpu;
    id<MTLCommandQueue> queue;
    CVMetalTextureCacheRef cache = nullptr;
    id<MTLBuffer> input;
    std::map<uint8_t*, id<MTLBuffer>> output; // the caller's picture memory
    int w, h;
    size_t bytes() const { return (size_t(w) * h * 2 + 16383) & ~size_t(16383); }
};
struct Layout { OSType type; int bits, sx, sy; bool full; };
const Layout layouts[] = {
    {kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, 8, 1, 1, false}, {kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, 8, 1, 1, true},
    {kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange, 8, 1, 0, false}, {kCVPixelFormatType_422YpCbCr8BiPlanarFullRange, 8, 1, 0, true},
    {kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange, 8, 0, 0, false}, {kCVPixelFormatType_444YpCbCr8BiPlanarFullRange, 8, 0, 0, true},
    {kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, 16, 1, 1, false}, {kCVPixelFormatType_420YpCbCr10BiPlanarFullRange, 16, 1, 1, true},
    {kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange, 16, 1, 0, false}, {kCVPixelFormatType_422YpCbCr10BiPlanarFullRange, 16, 1, 0, true},
    {kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange, 16, 0, 0, false}, {kCVPixelFormatType_444YpCbCr10BiPlanarFullRange, 16, 0, 0, true},
    {kCVPixelFormatType_422YpCbCr16BiPlanarVideoRange, 16, 1, 0, false}, {kCVPixelFormatType_444YpCbCr16BiPlanarVideoRange, 16, 0, 0, false},
};
const Layout* layoutOf(CVPixelBufferRef b) {
    const OSType t = CVPixelBufferGetPixelFormatType(b);
    for (auto& l : layouts) if (l.type == t) return &l;
    return nullptr;
}
Gpu* gpu(void) {
    static Gpu* g = [] () -> Gpu* {
        @autoreleasepool {
            id<MTLDevice> d = MTLCreateSystemDefaultDevice();
            if (!d) { fvLog("Metal: no GPU"); return nullptr; }
            NSError* e = nil;
            id<MTLLibrary> lib = [d newLibraryWithSource:@(source) options:nil error:&e];
            if (!lib) { fvLog("Metal: %s", e.localizedDescription.UTF8String); return nullptr; }
            auto g = new Gpu{d};
            g->planes = [d newComputePipelineStateWithFunction:[lib newFunctionWithName:@"planes"] error:&e];
            g->textures = [d newComputePipelineStateWithFunction:[lib newFunctionWithName:@"textures"] error:&e];
            if (!g->planes || !g->textures) { fvLog("Metal: %s", e.localizedDescription.UTF8String); return nullptr; }
            return g;
        }
    }();
    return g;
}
bool run(Converter* c, uint8_t* dst, const P& p, id<MTLComputePipelineState> pipe, void (^bind)(id<MTLComputeCommandEncoder>)) {
    auto& out = c->output[dst];
    if (!out) out = [c->gpu->device newBufferWithBytesNoCopy:dst length:c->bytes() options:MTLResourceStorageModeShared deallocator:nil];
    if (!out) { fvLog("Metal: the picture memory was not taken"); return false; }
    id<MTLCommandBuffer> cmd = [c->queue commandBuffer];
    id<MTLComputeCommandEncoder> e = [cmd computeCommandEncoder];
    [e setComputePipelineState:pipe];
    [e setBuffer:out offset:0 atIndex:1];
    [e setBytes:&p length:sizeof p atIndex:2];
    bind(e);
    [e dispatchThreads:MTLSizeMake(p.outHalfW, p.outH, 1) threadsPerThreadgroup:MTLSizeMake(pipe.threadExecutionWidth, 8, 1)];
    [e endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    if (cmd.status == MTLCommandBufferStatusCompleted) return true;
    fvLog("Metal: %s", cmd.error.localizedDescription.UTF8String ?: "failed");
    return false;
}
}
FV char* fv_gpu_name(void) { @autoreleasepool { return gpu() ? fvCopy(gpu()->device.name) : nullptr; } }

FV void* fv_convert_create(int w, int h) {
    @autoreleasepool {
        if (!gpu()) return nullptr;
        auto c = new Converter{gpu(), [gpu()->device newCommandQueue]};
        c->w = w; c->h = h;
        CVMetalTextureCacheCreate(nullptr, nullptr, c->gpu->device, nullptr, &c->cache);
        return c;
    }
}
FV void fv_convert_destroy(void* handle) {
    @autoreleasepool {
        auto c = static_cast<Converter*>(handle);
        if (c->cache) CFRelease(c->cache);
        delete c;
    }
}
FV int fv_convert_takes(CVPixelBufferRef b) { return b && layoutOf(b) && CVPixelBufferGetIOSurface(b); }

// A picture of VideoToolbox. w, h: the visible size. dst: whole memory pages (16 KB), at least w*h*2 of the output rounded up to them.
FV int fv_convert_pixels(void* handle, CVPixelBufferRef b, int w, int h, int full, uint8_t* dst, int x0, int y0, int fw, int fh) {
    @autoreleasepool {
        auto c = static_cast<Converter*>(handle);
        const Layout* l = layoutOf(b);
        if (!l || !c->cache) return 0;
        const bool wide = l->bits == 16;
        CVMetalTextureRef t0 = nullptr, t1 = nullptr;
        CVMetalTextureCacheCreateTextureFromImage(nullptr, c->cache, b, nullptr, wide ? MTLPixelFormatR16Unorm : MTLPixelFormatR8Unorm,
            CVPixelBufferGetWidthOfPlane(b, 0), CVPixelBufferGetHeightOfPlane(b, 0), 0, &t0);
        CVMetalTextureCacheCreateTextureFromImage(nullptr, c->cache, b, nullptr, wide ? MTLPixelFormatRG16Unorm : MTLPixelFormatRG8Unorm,
            CVPixelBufferGetWidthOfPlane(b, 1), CVPixelBufferGetHeightOfPlane(b, 1), 1, &t1);
        bool ok = false;
        if (t0 && t1) {
            P p = {uint32_t(w), uint32_t(h), uint32_t(c->w / 2), uint32_t(c->h), uint32_t(x0), uint32_t(y0), uint32_t(fw), uint32_t(fh)};
            p.sx2 = l->sx; p.sy2 = l->sy;
            p.cw = (w + (1 << l->sx) - 1) >> l->sx; p.ch = (h + (1 << l->sy) - 1) >> l->sy;
            p.mul = wide ? 65535.0f / 64 : 255.0f * 4; // 10 bit units; 16 bit samples hold them in their high bits
            p.full = full || l->full;
            p.same = fw == w && fh == h && x0 == 0 && y0 == 0 && l->sx == 1 && !p.full;
            ok = run(c, dst, p, c->gpu->textures, ^(id<MTLComputeCommandEncoder> e) {
                [e setTexture:CVMetalTextureGetTexture(t0) atIndex:0];
                [e setTexture:CVMetalTextureGetTexture(t1) atIndex:1];
            });
        }
        if (t0) CFRelease(t0);
        if (t1) CFRelease(t1);
        CVMetalTextureCacheFlush(c->cache, 0);
        return ok;
    }
}

// Planes of a CPU decoder (see SrcFormat in FfmpegVideo.cs): copied into one buffer first.
FV int fv_convert_planes(void* handle, const uint8_t* const* planes, const int* lines, int w, int h, int sx, int sy, int bytes, float mul, int full, int pairs,
                         uint8_t* dst, int x0, int y0, int fw, int fh) {
    @autoreleasepool {
        auto c = static_cast<Converter*>(handle);
        const int cw = (w + (1 << sx) - 1) >> sx, ch = (h + (1 << sy) - 1) >> sy;
        const size_t need = (size_t(w) * h + size_t(cw) * ch * 2) * bytes + 16;
        if (!c->input || c->input.length < need) c->input = [c->gpu->device newBufferWithLength:need options:MTLResourceStorageModeShared];
        if (!c->input) return 0;
        auto to = static_cast<uint8_t*>(c->input.contents);
        auto put = [&](const uint8_t* s, int line, size_t row, int rows) { for (int y = 0; y < rows; ++y, s += line, to += row) memcpy(to, s, row); };
        put(planes[0], lines[0], size_t(w) * bytes, h);
        put(planes[1], lines[1], size_t(cw) * bytes * (pairs ? 2 : 1), ch);
        if (!pairs) put(planes[2], lines[2], size_t(cw) * bytes, ch);
        P p = {uint32_t(w), uint32_t(h), uint32_t(c->w / 2), uint32_t(c->h), uint32_t(x0), uint32_t(y0), uint32_t(fw), uint32_t(fh)};
        p.wide = bytes == 2;
        p.uOff = w * h; p.vOff = pairs ? p.uOff + 1 : p.uOff + cw * ch;
        p.cw = cw; p.ch = ch; p.sx2 = sx; p.sy2 = sy;
        p.mul = mul; p.full = full; p.cstep = pairs ? 2 : 1;
        id<MTLBuffer> in = c->input;
        return run(c, dst, p, c->gpu->planes, ^(id<MTLComputeCommandEncoder> e) { [e setBuffer:in offset:0 atIndex:0]; });
    }
}
