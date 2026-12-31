// Still pictures (ImageIO: upright by their EXIF orientation, fitted, on black) and the small JPEG pictures of the cue list.
#import "fvmac.h"
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <vector>

// 32 bit B G R X, w x h, rows without gaps. 0 = could not be read
FV int fv_image(const char* path, int w, int h, uint8_t* bgrx) {
    @autoreleasepool {
        CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:@(path)], nullptr);
        if (!src) return 0;
        NSDictionary* p = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(src, 0, nullptr));
        const int pw = [p[(id)kCGImagePropertyPixelWidth] intValue], ph = [p[(id)kCGImagePropertyPixelHeight] intValue];
        // a "thumbnail" of the full size is the picture turned upright
        CGImageRef img = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)@{
            (id)kCGImageSourceCreateThumbnailFromImageAlways: @YES, (id)kCGImageSourceCreateThumbnailWithTransform: @YES,
            (id)kCGImageSourceThumbnailMaxPixelSize: @(MAX(1, MAX(pw, ph)))});
        CFRelease(src);
        if (!img) return 0;
        CGColorSpaceRef rgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef c = CGBitmapContextCreate(bgrx, w, h, 8, size_t(w) * 4, rgb, uint32_t(kCGImageAlphaNoneSkipFirst) | uint32_t(kCGBitmapByteOrder32Little));
        CGColorSpaceRelease(rgb);
        if (!c) { CGImageRelease(img); return 0; }
        CGContextSetRGBFillColor(c, 0, 0, 0, 1);
        CGContextFillRect(c, CGRectMake(0, 0, w, h));
        CGContextSetInterpolationQuality(c, kCGInterpolationHigh);
        const double iw = CGImageGetWidth(img), ih = CGImageGetHeight(img), scale = MIN(w / iw, h / ih);
        const double fw = round(iw * scale), fh = round(ih * scale);
        CGContextDrawImage(c, CGRectMake(floor((w - fw) / 2), h - fh - floor((h - fh) / 2), fw, fh), img);
        CGContextRelease(c);
        CGImageRelease(img);
        return 1;
    }
}

FV int fv_jpeg(const char* path, const uint8_t* bgrx, int w, int h, double quality) {
    @autoreleasepool {
        CGColorSpaceRef rgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGDataProviderRef data = CGDataProviderCreateWithData(nullptr, bgrx, size_t(w) * h * 4, nullptr);
        CGImageRef img = CGImageCreate(w, h, 8, 32, size_t(w) * 4, rgb, uint32_t(kCGImageAlphaNoneSkipFirst) | uint32_t(kCGBitmapByteOrder32Little), data, nullptr, false, kCGRenderingIntentDefault);
        CGImageDestinationRef dst = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:@(path)], (__bridge CFStringRef)UTTypeJPEG.identifier, 1, nullptr);
        bool ok = false;
        if (dst && img) {
            CGImageDestinationAddImage(dst, img, (__bridge CFDictionaryRef)@{(id)kCGImageDestinationLossyCompressionQuality: @(quality)});
            ok = CGImageDestinationFinalize(dst);
        }
        if (dst) CFRelease(dst);
        CGImageRelease(img);
        CGDataProviderRelease(data);
        CGColorSpaceRelease(rgb);
        return ok;
    }
}
