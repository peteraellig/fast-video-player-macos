// The window (WKWebView, the counterpart of WebView2 on Windows), menu, questions, file windows, and what the system wants from
// a playout program: no naps, exact timers. The page is served through the scheme fvplayer:// (no network port).
#import "fvmac.h"
#import <WebKit/WebKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <mach/thread_policy.h>
#include <pthread.h>
#include <signal.h>

typedef void (*TextCallback)(const char*);
typedef void (*ActionCallback)(void*);
typedef int (*QuitCallback)(void);
// path -> bytes (kept until the next call from the same thread); mime is written. 0 = not found
typedef int (*ServeCallback)(const char* path, const uint8_t** data, int64_t* length, const char** mime);
static struct { TextCallback message, log, open; QuitCallback mayQuit; ServeCallback serve; ActionCallback run; TextCallback screen; } cb;

static NSWindow* window;
static WKWebView* web;
static NSString* appTitle = @"FastVideo Media Player";
static NSArray<NSString*>* dropped; // files of the last drop on the page
static BOOL leaving;

void fvMain(void (^block)(void)) {
    CFRunLoopRef main = CFRunLoopGetMain();
    CFRunLoopPerformBlock(main, kCFRunLoopCommonModes, block);
    CFRunLoopWakeUp(main);
}
char* fvCopy(NSString* s) { return strdup(s.UTF8String ?: ""); }
char* fvJson(id object) {
    NSData* d = [NSJSONSerialization dataWithJSONObject:object options:0 error:nil];
    return fvCopy([[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding]);
}
void fvLog(const char* format, ...) {
    char text[600];
    va_list a;
    va_start(a, format);
    vsnprintf(text, sizeof text, format, a);
    va_end(a);
    if (cb.log) cb.log(text);
}
FV void fv_free(void* p) { free(p); }
FV void fv_main(void* context) { fvMain(^{ cb.run(context); }); }

static NSString* js(NSString* json) { // U+2028/2029 end a line in older JavaScript
    return [[json stringByReplacingOccurrencesOfString:@"\u2028" withString:@"\\u2028"] stringByReplacingOccurrencesOfString:@"\u2029" withString:@"\\u2029"];
}

// ---- the page ----
@interface FVWeb : WKWebView
@end
@implementation FVWeb
// A web page gets no paths of dropped files: they are taken here, just before the page sees the drop.
- (BOOL)performDragOperation:(id<NSDraggingInfo>)info {
    NSArray<NSURL*>* urls = [info.draggingPasteboard readObjectsForClasses:@[NSURL.class] options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
    NSMutableArray* paths = [NSMutableArray array];
    for (NSURL* u in urls) if (u.filePathURL.path) [paths addObject:u.filePathURL.path];
    dropped = paths;
    return [super performDragOperation:info];
}
- (BOOL)acceptsFirstMouse:(NSEvent*)e { return YES; } // the first click on the window already works (GO)
@end

@interface FVDelegate : NSObject <NSApplicationDelegate, NSWindowDelegate, WKUIDelegate, WKNavigationDelegate, WKScriptMessageHandler, WKURLSchemeHandler>
@end
@implementation FVDelegate

- (void)userContentController:(WKUserContentController*)c didReceiveScriptMessage:(WKScriptMessage*)m {
    if (![m.body isKindOfClass:NSString.class]) return;
    NSString* text = m.body;
    // later, outside WebKit's own call: a question box may follow
    fvMain(^{ cb.message(text.UTF8String); });
}
- (void)webView:(WKWebView*)v startURLSchemeTask:(id<WKURLSchemeTask>)task {
    NSURL* url = task.request.URL;
    const uint8_t* data = nullptr;
    int64_t length = 0;
    const char* mime = "text/plain";
    const bool found = cb.serve((url.path.length ? url.path : @"/").UTF8String, &data, &length, &mime) != 0;
    NSHTTPURLResponse* r = [[NSHTTPURLResponse alloc] initWithURL:url statusCode:found ? 200 : 404 HTTPVersion:@"HTTP/1.1"
        headerFields:@{@"Content-Type": @(mime), @"Cache-Control": @"no-store", @"Access-Control-Allow-Origin": @"*"}];
    [task didReceiveResponse:r];
    if (found) [task didReceiveData:[NSData dataWithBytes:data length:NSUInteger(length)]];
    [task didFinish];
}
- (void)webView:(WKWebView*)v stopURLSchemeTask:(id<WKURLSchemeTask>)task {}

// the page never leaves the program's own content
- (void)webView:(WKWebView*)v decidePolicyForNavigationAction:(WKNavigationAction*)a decisionHandler:(void (^)(WKNavigationActionPolicy))decide {
    decide([a.request.URL.scheme isEqualToString:@"fvplayer"] ? WKNavigationActionPolicyAllow : WKNavigationActionPolicyCancel);
}
- (void)webViewWebContentProcessDidTerminate:(WKWebView*)v { // it would stay white; the outputs are not concerned
    fvLog("the page's process ended, loading it again");
    [v reload];
}
- (void)webView:(WKWebView*)v runJavaScriptConfirmPanelWithMessage:(NSString*)m initiatedByFrame:(WKFrameInfo*)f completionHandler:(void (^)(BOOL))done {
    NSAlert* a = [[NSAlert alloc] init];
    a.messageText = appTitle;
    a.informativeText = m;
    [a addButtonWithTitle:@"OK"];
    [a addButtonWithTitle:@"Cancel"].keyEquivalent = @"\033";
    [a beginSheetModalForWindow:window completionHandler:^(NSModalResponse r) { done(r == NSAlertFirstButtonReturn); }];
}
- (void)webView:(WKWebView*)v runJavaScriptAlertPanelWithMessage:(NSString*)m initiatedByFrame:(WKFrameInfo*)f completionHandler:(void (^)(void))done {
    NSAlert* a = [[NSAlert alloc] init];
    a.messageText = appTitle;
    a.informativeText = m;
    [a beginSheetModalForWindow:window completionHandler:^(NSModalResponse r) { done(); }];
}

// ---- program and window: closing the window ends the player, as on Windows ----
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication*)app {
    if (NSApp.modalWindow) return NSTerminateCancel; // a question is open
    if (cb.mayQuit && !cb.mayQuit()) return NSTerminateCancel;
    leaving = YES;
    return NSTerminateNow;
}
- (BOOL)windowShouldClose:(NSWindow*)w { fvMain(^{ [NSApp terminate:nil]; }); return NO; }
- (void)windowDidChangeScreen:(NSNotification*)n {
    NSNumber* id = window.screen.deviceDescription[@"NSScreenNumber"];
    if (id && cb.screen) cb.screen(id.stringValue.UTF8String);
}
- (BOOL)applicationShouldHandleReopen:(NSApplication*)app hasVisibleWindows:(BOOL)flag { [self show:nil]; return NO; }
- (void)application:(NSApplication*)app openFiles:(NSArray<NSString*>*)files {
    NSString* f = files.firstObject; // a .cuelist opened in the Finder
    if (f && cb.open) fvMain(^{ cb.open(f.UTF8String); });
    [app replyToOpenOrPrint:NSApplicationDelegateReplySuccess];
}
- (void)show:(id)s { [window makeKeyAndOrderFront:nil]; [NSApp activateIgnoringOtherApps:YES]; }
- (void)reload:(id)s { [web reload]; }
- (void)command:(NSMenuItem*)item { cb.message([NSString stringWithFormat:@"{\"cmd\":\"%@\"}", item.representedObject].UTF8String); }
@end
static FVDelegate* delegate;

static NSMenu* submenu(NSMenu* bar, NSString* title) {
    NSMenuItem* item = [[NSMenuItem alloc] init];
    item.submenu = [[NSMenu alloc] initWithTitle:title];
    [bar addItem:item];
    return item.submenu;
}
static void command(NSMenu* m, NSString* title, NSString* cmd, NSString* key) {
    NSMenuItem* i = [m addItemWithTitle:title action:@selector(command:) keyEquivalent:key];
    i.target = delegate;
    i.representedObject = cmd;
}
static void makeMenu(void) {
    NSMenu* bar = [[NSMenu alloc] init];
    NSMenu* app = submenu(bar, appTitle);
    [app addItemWithTitle:[@"About " stringByAppendingString:appTitle] action:@selector(orderFrontStandardAboutPanel:) keyEquivalent:@""];
    [app addItem:NSMenuItem.separatorItem];
    [app addItemWithTitle:[@"Hide " stringByAppendingString:appTitle] action:@selector(hide:) keyEquivalent:@"h"];
    [app addItem:NSMenuItem.separatorItem];
    [app addItemWithTitle:[@"Quit " stringByAppendingString:appTitle] action:@selector(terminate:) keyEquivalent:@"q"];
    NSMenu* file = submenu(bar, @"File");
    command(file, @"New List", @"newList", @"n");
    command(file, @"Open List…", @"openList", @"o");
    command(file, @"Save List", @"saveList", @"s");
    command(file, @"Save List As…", @"saveListAs", @"S");
    [file addItem:NSMenuItem.separatorItem];
    command(file, @"Add Media…", @"addFiles", @"");
    // without an Edit menu, Cmd-C/V/X/A do nothing in the fields of the page
    NSMenu* edit = submenu(bar, @"Edit");
    [edit addItemWithTitle:@"Undo" action:@selector(undo:) keyEquivalent:@"z"];
    [edit addItemWithTitle:@"Redo" action:@selector(redo:) keyEquivalent:@"Z"];
    [edit addItem:NSMenuItem.separatorItem];
    [edit addItemWithTitle:@"Cut" action:@selector(cut:) keyEquivalent:@"x"];
    [edit addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
    [edit addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@"v"];
    [edit addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];
    NSMenu* win = submenu(bar, @"Window");
    [win addItemWithTitle:@"Minimize" action:@selector(performMiniaturize:) keyEquivalent:@"m"];
    [win addItemWithTitle:@"Zoom" action:@selector(performZoom:) keyEquivalent:@""];
    [win addItem:NSMenuItem.separatorItem];
    [win addItemWithTitle:appTitle action:@selector(show:) keyEquivalent:@"0"].target = delegate;
    NSApp.windowsMenu = win;
    NSApp.mainMenu = bar;
}

FV void fv_init(TextCallback message, TextCallback log, TextCallback open, QuitCallback mayQuit, ServeCallback serve, ActionCallback run, TextCallback screen) {
    cb = {message, log, open, mayQuit, serve, run, screen};
}

// Runs the program until it quits. withWindow = 0: tests, no Dock icon, no window (HDMI needs the main thread all the same).
FV void fv_run(int withWindow) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        NSApp.activationPolicy = withWindow ? NSApplicationActivationPolicyRegular : NSApplicationActivationPolicyAccessory;
        delegate = [[FVDelegate alloc] init];
        if (withWindow) {
            NSApp.delegate = delegate;
            makeMenu();
            // 1680 x 1050 page pixels show everything (as on Windows), less where the screen is smaller
            NSRect s = NSScreen.mainScreen.visibleFrame;
            const CGFloat bar = 28, w = MIN(1680, s.size.width), h = MIN(1050, s.size.height - bar);
            window = [[NSWindow alloc] initWithContentRect:NSMakeRect(NSMidX(s) - w / 2, NSMidY(s) - (h + bar) / 2, w, h)
                styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
                backing:NSBackingStoreBuffered defer:NO];
            window.title = appTitle;
            window.contentMinSize = NSMakeSize(MIN(1300, s.size.width), MIN(700, s.size.height - bar));
            window.releasedWhenClosed = NO;
            window.delegate = delegate;
            window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua]; // the page is dark: scroll bars, menus of the page too
            window.backgroundColor = [NSColor colorWithSRGBRed:11 / 255.0 green:37 / 255.0 blue:71 / 255.0 alpha:1];
            [window setFrameAutosaveName:@"FastVideoPlayerMain"];
            WKWebViewConfiguration* cfg = [[WKWebViewConfiguration alloc] init];
            [cfg.userContentController addScriptMessageHandler:delegate name:@"fv"];
            [cfg setURLSchemeHandler:delegate forURLScheme:@"fvplayer"];
            // the page goes on at full speed when another window covers it (countdown, meters)
            @try { [cfg.preferences setValue:@NO forKey:@"pageVisibilityBasedProcessSuppressionEnabled"]; } @catch (NSException*) {}
            web = [[FVWeb alloc] initWithFrame:window.contentView.bounds configuration:cfg];
            web.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
            web.UIDelegate = delegate;
            web.navigationDelegate = delegate;
            [web setValue:@NO forKey:@"drawsBackground"]; // no white flash before the page draws
            if (@available(macOS 13.3, *)) web.inspectable = YES;
            window.contentView = web;
            [web loadRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:@"fvplayer://app/index.html"]]];
            [window makeKeyAndOrderFront:nil];
            [window makeFirstResponder:web];
            [NSApp activateIgnoringOtherApps:YES];
            [delegate windowDidChangeScreen:[NSNotification notificationWithName:NSWindowDidChangeScreenNotification object:window]];
        }
        [NSApp run];
    }
}
// Ends the program; the question whether it may was put already (update, restart).
FV void fv_quit(void) { fvMain(^{ [NSApp terminate:nil]; }); }

FV void fv_post(const char* json) {
    if (!web || leaving) return;
    [web evaluateJavaScript:[NSString stringWithFormat:@"window.fvMessage&&fvMessage(%@)", js(@(json))] completionHandler:nil];
}
static NSButton* buttonNamed(NSView* v, NSString* name) {
    if ([v isKindOfClass:NSButton.class] && [((NSButton*)v).title isEqualToString:name]) return (NSButton*)v;
    for (NSView* s in v.subviews) if (NSButton* b = buttonNamed(s, name)) return b;
    return nil;
}
// tests: a script for the page, or "!Name" = press that button of the open question, "!quit" = Cmd-Q
FV void fv_script(const char* text) {
    if (!strcmp(text, "!quit")) { [NSApp terminate:nil]; return; }
    if (*text == '!') { [buttonNamed(NSApp.modalWindow.contentView, @(text + 1)) performClick:nil]; return; }
    [web evaluateJavaScript:@(text) completionHandler:^(id r, NSError* e) { fvLog("script: %s", [NSString stringWithFormat:@"%@", e ?: r].UTF8String); }];
}
FV char* fv_dropped(void) { NSArray* d = dropped ?: @[]; dropped = nil; return fvJson(d); }

// ---- questions and file windows (main thread) ----
// buttons: separated by "|", the first one is at the right. Returns its number. Return = button def, Esc = the last one.
FV int fv_ask(const char* text, const char* buttons, int def, int warning) {
    @autoreleasepool {
        NSAlert* a = [[NSAlert alloc] init];
        a.alertStyle = warning ? NSAlertStyleCritical : NSAlertStyleInformational;
        NSString* t = @(text);
        const NSRange cut = [t rangeOfString:@"\n\n"]; // first paragraph bold, as macOS does it
        if (t.length < 90 || cut.location == NSNotFound || cut.location > 160) { a.messageText = appTitle; a.informativeText = t; }
        else { a.messageText = [t substringToIndex:cut.location]; a.informativeText = [t substringFromIndex:cut.location + 2]; }
        NSArray<NSString*>* b = [@(buttons) componentsSeparatedByString:@"|"];
        for (NSUInteger i = 0; i < b.count; ++i) {
            NSButton* button = [a addButtonWithTitle:b[i]];
            button.keyEquivalent = int(i) == def ? @"\r" : i == b.count - 1 ? @"\033" : @"";
        }
        [NSApp activateIgnoringOtherApps:YES];
        return int([a runModal] - NSAlertFirstButtonReturn);
    }
}
static NSArray<UTType*>* typesOf(const char* extensions) {
    NSMutableArray* types = [NSMutableArray array];
    for (NSString* e in [@(extensions) componentsSeparatedByString:@"|"]) {
        UTType* t = e.length ? [UTType typeWithFilenameExtension:e] : nil;
        if (t) [types addObject:t];
    }
    return types;
}
// JSON list of the chosen paths, empty when cancelled.
FV char* fv_open_files(const char* title, const char* extensions, const char* folder, int several) {
    @autoreleasepool {
        NSOpenPanel* p = [NSOpenPanel openPanel];
        p.message = @(title);
        p.allowsMultipleSelection = several != 0;
        p.canChooseDirectories = several != 0;
        p.allowedContentTypes = typesOf(extensions);
        p.allowsOtherFileTypes = YES;
        if (*folder) p.directoryURL = [NSURL fileURLWithPath:@(folder) isDirectory:YES];
        NSMutableArray* paths = [NSMutableArray array];
        if ([p runModal] == NSModalResponseOK) for (NSURL* u in p.URLs) [paths addObject:u.path];
        return fvJson(paths);
    }
}
FV char* fv_save_file(const char* title, const char* extension, const char* folder, const char* name) {
    @autoreleasepool {
        NSSavePanel* p = [NSSavePanel savePanel];
        p.message = @(title);
        p.allowedContentTypes = typesOf(extension);
        p.canCreateDirectories = YES;
        p.nameFieldStringValue = @(name);
        if (*folder) p.directoryURL = [NSURL fileURLWithPath:@(folder) isDirectory:YES];
        return fvCopy([p runModal] == NSModalResponseOK ? p.URL.path : @"");
    }
}
FV void fv_open_url(const char* url) {
    @autoreleasepool { [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:@(url)]]; }
}

// ---- the system leaves the player alone ----
static id<NSObject> activity;
FV void fv_no_nap(void) {
    // no App Nap, no sleep of the Mac, exact timers - whatever the window does
    activity = [NSProcessInfo.processInfo beginActivityWithOptions:NSActivityUserInitiated | NSActivityLatencyCritical reason:@"media playout"];
}
// The calling thread gets its time on the spot, as the sound threads of the system do.
FV int fv_realtime(double periodMs, double workMs, double limitMs) {
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    const double unit = 1e6 * tb.denom / tb.numer; // ms -> ticks
    thread_time_constraint_policy_data_t p = {uint32_t(periodMs * unit), uint32_t(workMs * unit), uint32_t(limitMs * unit), 1};
    return thread_policy_set(pthread_mach_thread_np(pthread_self()), THREAD_TIME_CONSTRAINT_POLICY, thread_policy_t(&p), THREAD_TIME_CONSTRAINT_POLICY_COUNT);
}
FV void fv_thread_high(void) { pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0); }
