// macOS services the app only touches now and then: login items (SMAppService), links and files
// macOS asks us to open, other running copies of Diri, and another bundle's Info.plist.
// Odin side: open_handler.odin, login_items.odin, odin_copies.odin.

#import <Cocoa/Cocoa.h>
#include <dlfcn.h>
#include <string.h>

#include "platform.h"

static int32_t put_utf8(NSString *s, char *out, int32_t cap) {
    if (!s || !out || cap <= 0) return 0;
    const char *u = s.UTF8String;
    if (!u) return 0;
    int32_t n = (int32_t)strlen(u);
    if (n >= cap) return 0; // half a link or path is worse than none
    memcpy(out, u, (size_t)n + 1);
    return n;
}

// ── Links and files ─────────────────────────────────────────────────────────

static NSMutableArray<NSString *> *g_open_queue; // main thread only

void diri_os_queue_open_urls(NSArray<NSURL *> *urls) {
    if (!g_open_queue) g_open_queue = [NSMutableArray array];
    for (NSURL *u in urls) {
        if (g_open_queue.count >= 16) break; // a stuck queue must not grow
        // Files go as "file:" and the plain path, so no second party decodes %-escapes.
        NSString *s = u.isFileURL ? (u.path ? [@"file:" stringByAppendingString:u.path] : nil) : u.absoluteString;
        if (s.length) [g_open_queue addObject:s];
    }
    diri_os_request_render();
}

int32_t diri_os_take_open(char *out, int32_t cap) {
    if (!g_open_queue.count) return 0;
    @autoreleasepool {
        NSString *s = g_open_queue.firstObject;
        [g_open_queue removeObjectAtIndex:0];
        int32_t n = put_utf8(s, out, cap);
        return n > 0 ? n : -1; // -1: there was one, but it doesn't fit
    }
}

void diri_os_show_notice(const char *title, const char *body) {
    @autoreleasepool {
        NSWindow *win = NSApp.mainWindow ?: NSApp.keyWindow;
        if (!win) for (NSWindow *w in NSApp.windows) if (w.isVisible && w.canBecomeMainWindow) { win = w; break; }
        if (!win || win.attachedSheet) return;
        NSAlert *a = [[NSAlert alloc] init];
        a.messageText = [NSString stringWithUTF8String:title] ?: @"";
        a.informativeText = [NSString stringWithUTF8String:body] ?: @"";
        [a beginSheetModalForWindow:win completionHandler:nil];
    }
}

// ── Login items ─────────────────────────────────────────────────────────────
// Every call below can take seconds (an XPC round trip to Background Task Management): background
// threads only. 0 = off, 1 = on, 2 = waits for the person in System Settings, -1 = not available.

@interface NSObject (DiriSMAppService)
+ (id)mainAppService;
+ (id)daemonServiceWithPlistName:(NSString *)name;
+ (void)openSystemSettingsLoginItems;
- (NSInteger)status;
- (BOOL)registerAndReturnError:(NSError **)error;
- (BOOL)unregisterAndReturnError:(NSError **)error;
@end

static Class sm_class(void) {
    static Class c;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (![NSBundle.mainBundle.bundlePath hasSuffix:@".app"]) return; // a bare binary has no login item
        dlopen("/System/Library/Frameworks/ServiceManagement.framework/ServiceManagement", RTLD_LAZY);
        c = NSClassFromString(@"SMAppService");
    });
    return c;
}

static id sm_service(const char *plist) {
    Class c = sm_class();
    if (!c) return nil;
    if (!plist || !plist[0]) return [c mainAppService];
    NSString *name = [NSString stringWithUTF8String:plist];
    NSString *path = [NSBundle.mainBundle.bundlePath stringByAppendingFormat:@"/Contents/Library/LaunchDaemons/%@", name];
    if (![NSFileManager.defaultManager fileExistsAtPath:path]) return nil;
    return [c daemonServiceWithPlistName:name];
}

int32_t diri_os_login_item_status(const char *plist) {
    @autoreleasepool {
        id s = sm_service(plist);
        if (!s) return -1;
        NSInteger st = [s status];
        // 3 is "not found": macOS says it for a service that was never registered.
        return st >= 0 && st <= 2 ? (int32_t)st : (st == 3 ? 0 : -1);
    }
}

int32_t diri_os_login_item_set(const char *plist, bool on, char *err, int32_t err_cap) {
    if (err && err_cap > 0) err[0] = 0;
    @autoreleasepool {
        id s = sm_service(plist);
        if (!s) return -1;
        NSError *e = nil;
        BOOL ok = on ? [s registerAndReturnError:&e] : [s unregisterAndReturnError:&e];
        int32_t now = diri_os_login_item_status(plist);
        if (!ok && !(on && now == 2)) put_utf8(e.localizedDescription ?: @"", err, err_cap);
        return now;
    }
}

void diri_os_login_items_open_settings(void) {
    @autoreleasepool {
        Class c = sm_class();
        if (c) [c openSystemSettingsLoginItems];
    }
}

// ── Other copies ────────────────────────────────────────────────────────────

int32_t diri_bundle_string(const char *app_path, const char *key, char *out, int32_t cap) {
    @autoreleasepool {
        NSString *p = [NSString stringWithUTF8String:app_path];
        NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:[p stringByAppendingString:@"/Contents/Info.plist"]];
        id v = d[[NSString stringWithUTF8String:key]];
        return [v isKindOfClass:NSString.class] ? put_utf8(v, out, cap) : 0;
    }
}

void diri_os_quit(void) {
    dispatch_async(dispatch_get_main_queue(), ^{ [NSApp terminate:nil]; });
}

int32_t diri_os_main_bundle(char *out_path, int32_t cap) {
    @autoreleasepool {
        NSString *p = NSBundle.mainBundle.bundlePath;
        return [p hasSuffix:@".app"] ? put_utf8(p, out_path, cap) : 0;
    }
}

bool diri_os_other_copy(const char *bundle_id, const char *exe_name, int32_t action) {
    @autoreleasepool {
        bool found = false;
        NSString *bid = [NSString stringWithUTF8String:bundle_id];
        NSString *exe = [NSString stringWithUTF8String:exe_name];
        for (NSRunningApplication *a in [NSRunningApplication runningApplicationsWithBundleIdentifier:bid]) {
            if (a.processIdentifier == getpid() || a.terminated) continue;
            if (![a.executableURL.lastPathComponent isEqualToString:exe]) continue;
            found = true;
            if (action == 1) [a terminate]; // the same as Quit: it saves its window and goes
            if (action == 2) [a activateWithOptions:0];
        }
        return found;
    }
}
