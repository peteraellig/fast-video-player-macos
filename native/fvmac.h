// Native macOS side of the FastVideo Media Player: C functions called from C# (mac/Native.cs). Strings returned as char* are
// UTF-8 and freed with fv_free. Objects are passed as void* and released by their own destroy function.
#pragma once
#include <stdint.h>
#define FV extern "C" __attribute__((visibility("default")))

#ifdef __OBJC__
#import <Cocoa/Cocoa.h>
// Runs a block on the main thread, also while a question box is open. dispatch_async(main) would not: a question opened inside
// such a block holds up the whole main queue until it is answered.
void fvMain(void (^block)(void));
char* fvCopy(NSString* s);
char* fvJson(id object);
#endif
void fvLog(const char* format, ...) __attribute__((format(printf, 1, 2)));
