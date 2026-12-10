// macOS Sparkle 2 dynamic runtime bridge + NSURLSession Appcast fallback.
//
// Zero link-time dependency on Sparkle.framework:
// - In raw dev builds (`build/diri-odin`), `Sparkle.framework` is absent, so
//   `diri_os_updater_init()` is a fast no-op and the Odin updater can fall back
//   to `diri_os_updater_fetch_appcast()` over HTTPS via `NSURLSession`.
// - In release `Diri.app` bundles with `Contents/Frameworks/Sparkle.framework`
//   embedded, `diri_os_updater_init()` dynamically `dlopen`s Sparkle and starts
//   `SPUStandardUpdaterController` with `startingUpdater:YES`, unlocking full
//   native Sparkle 2 UI, EdDSA verification, delta updates, and atomic relaunch.

#import <Cocoa/Cocoa.h>
#import <objc/message.h>
#import <mach-o/dyld.h>
#include <dlfcn.h>
#include <libgen.h>
#include <limits.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#ifndef DIRI_APP_VERSION_FALLBACK
#define DIRI_APP_VERSION_FALLBACK "2.0.0"
#endif

#ifndef DIRI_APP_BUILD_FALLBACK
#define DIRI_APP_BUILD_FALLBACK "200"
#endif

static void *g_sparkle_handle = NULL;
static id g_sparkle_controller = nil;
static bool g_sparkle_ready = false;
static bool g_sparkle_init_attempted = false;
static id g_sparkle_delegate = nil;

// An update Sparkle downloaded, verified (EdDSA + code signature) and staged. It installs when the
// app quits; `g_install_now` installs it now and reopens the app (the "Restart to update" button).
static volatile bool g_update_staged = false;
static char g_update_version[64];
static void (^g_install_now)(void) = nil;

void diri_os_request_render(void);

// DIRI_UPDATE_FEED_URL: tests point a build at a local feed. Only https, or http on this Mac.
static NSString *feed_override(void) {
    const char *env = getenv("DIRI_UPDATE_FEED_URL");
    if (!env || env[0] == '\0') return nil;
    NSURL *u = [NSURL URLWithString:[NSString stringWithUTF8String:env]];
    if (!u) return nil;
    NSString *scheme = u.scheme.lowercaseString, *host = u.host.lowercaseString;
    bool ok = [scheme isEqualToString:@"https"] ||
              ([scheme isEqualToString:@"http"] && ([host isEqualToString:@"127.0.0.1"] || [host isEqualToString:@"localhost"]));
    return ok ? u.absoluteString : nil;
}

static NSString *item_version(id item) {
    SEL s = NSSelectorFromString(@"displayVersionString");
    if (item && [item respondsToSelector:s]) {
        typedef id (*GetFn)(id, SEL);
        id v = ((GetFn)objc_msgSend)(item, s);
        if ([v isKindOfClass:[NSString class]]) return v;
    }
    return @"";
}

// SPUUpdaterDelegate, by selector: Sparkle is loaded at run time, so there is no protocol to adopt.
@interface DiriSparkleDelegate : NSObject
@end

@implementation DiriSparkleDelegate
- (NSString *)feedURLStringForUpdater:(id)updater {
    (void)updater;
    return feed_override(); // nil: Info.plist SUFeedURL
}
- (void)updater:(id)updater didFindValidUpdate:(id)item {
    (void)updater;
    fprintf(stderr, "diri updater: found %s\n", item_version(item).UTF8String);
}
- (void)updater:(id)updater didDownloadUpdate:(id)item {
    (void)updater;
    fprintf(stderr, "diri updater: downloaded %s\n", item_version(item).UTF8String);
}
- (void)updater:(id)updater failedToDownloadUpdate:(id)item error:(NSError *)error {
    (void)updater;
    fprintf(stderr, "diri updater: download of %s failed: %s\n", item_version(item).UTF8String, error.localizedDescription.UTF8String);
}
- (void)updater:(id)updater didAbortWithError:(NSError *)error {
    (void)updater;
    fprintf(stderr, "diri updater: stopped: %s\n", error.localizedDescription.UTF8String);
}
// Sparkle calls this once the update is extracted and its signatures check out. Returning YES
// keeps Sparkle quiet: it installs on quit, and the app offers "Restart to update" meanwhile.
// Agents and terminals live in the daemon (its own launchd job), so quitting the app never ends
// them; the reopened app's hello makes the daemon exec the new binary in place (daemon_handoff.odin).
- (BOOL)updater:(id)updater willInstallUpdateOnQuit:(id)item immediateInstallationBlock:(void (^)(void))block {
    (void)updater;
    NSString *v = item_version(item);
    strlcpy(g_update_version, v.UTF8String ? v.UTF8String : "", sizeof(g_update_version));
    g_install_now = [block copy];
    g_update_staged = true;
    fprintf(stderr, "diri updater: staged %s, installs on quit\n", g_update_version);
    diri_os_request_render();
    return YES;
}
@end

static int32_t copy_nsstring_utf8(NSString *str, const char *fallback, char *out_buf, int32_t cap) {
    if (!out_buf || cap <= 1) return 0;
    const char *src = NULL;
    if (str && [str isKindOfClass:[NSString class]] && str.length > 0) {
        src = [str UTF8String];
    }
    if (!src || src[0] == '\0') {
        src = fallback ? fallback : "";
    }
    size_t n = strlen(src);
    if ((int32_t)n >= cap) n = (size_t)(cap - 1);
    if (n > 0) memcpy(out_buf, src, n);
    out_buf[n] = '\0';
    return (int32_t)n;
}

static bool resolve_sparkle_framework_path(char *out_path, size_t out_cap) {
    if (!out_path || out_cap < 32) return false;
    out_path[0] = '\0';

    // 1. Standard bundle path: Diri.app/Contents/Frameworks/Sparkle.framework/Sparkle
    NSString *fw_dir = [[NSBundle mainBundle] privateFrameworksPath];
    if (fw_dir && fw_dir.length > 0) {
        NSString *candidate = [fw_dir stringByAppendingPathComponent:@"Sparkle.framework/Sparkle"];
        const char *cpath = [candidate fileSystemRepresentation];
        if (cpath && access(cpath, R_OK) == 0) {
            size_t len = strlen(cpath);
            if (len < out_cap) {
                memcpy(out_path, cpath, len + 1);
                return true;
            }
        }
    }

    // 2. Fallback via @executable_path/../Frameworks/Sparkle.framework/Sparkle
    char exe_buf[PATH_MAX];
    uint32_t exe_sz = (uint32_t)sizeof(exe_buf);
    if (_NSGetExecutablePath(exe_buf, &exe_sz) == 0) {
        char resolved[PATH_MAX];
        const char *base = realpath(exe_buf, resolved) ? resolved : exe_buf;
        char dir_copy[PATH_MAX];
        strlcpy(dir_copy, base, sizeof(dir_copy));
        char *exe_dir = dirname(dir_copy);
        if (exe_dir) {
            int written = snprintf(out_path, out_cap, "%s/../Frameworks/Sparkle.framework/Sparkle", exe_dir);
            if (written > 0 && (size_t)written < out_cap && access(out_path, R_OK) == 0) {
                return true;
            }
        }
    }

    out_path[0] = '\0';
    return false;
}

static void sparkle_init_on_main_thread(void) {
    if (g_sparkle_init_attempted) return;
    g_sparkle_init_attempted = true;

    @autoreleasepool {
        char fw_path[PATH_MAX];
        if (!resolve_sparkle_framework_path(fw_path, sizeof(fw_path))) {
            return;
        }

        // No feed (local installs, dev builds): leave Sparkle unloaded. Started without one, it
        // shows an error alert on every launch.
        NSString *feed = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"SUFeedURL"];
        if (feed_override() == nil && (![feed isKindOfClass:[NSString class]] || feed.length == 0)) {
            return;
        }

        void *handle = dlopen(fw_path, RTLD_LAZY | RTLD_LOCAL);
        if (!handle) {
            return;
        }

        Class controller_cls = NSClassFromString(@"SPUStandardUpdaterController");
        SEL init_sel = NSSelectorFromString(@"initWithStartingUpdater:updaterDelegate:userDriverDelegate:");
        if (!controller_cls || ![controller_cls instancesRespondToSelector:init_sel]) {
            dlclose(handle);
            return;
        }

        @try {
            typedef id (*AllocFn)(Class, SEL);
            typedef id (*InitControllerFn)(id, SEL, BOOL, id, id);

            g_sparkle_delegate = [[DiriSparkleDelegate alloc] init];
            id allocated = ((AllocFn)objc_msgSend)(controller_cls, @selector(alloc));
            id controller = ((InitControllerFn)objc_msgSend)(allocated, init_sel, YES, g_sparkle_delegate, nil);
            if (controller) {
                g_sparkle_handle = handle;
                g_sparkle_controller = controller;
                g_sparkle_ready = true;
            } else {
                dlclose(handle);
            }
        } @catch (NSException *ex) {
            (void)ex;
            g_sparkle_controller = nil;
            g_sparkle_ready = false;
            dlclose(handle);
        }
    }
}

void diri_os_updater_init(void) {
    if (g_sparkle_init_attempted) return;
    if ([NSThread isMainThread]) {
        sparkle_init_on_main_thread();
    } else {
        dispatch_sync(dispatch_get_main_queue(), ^{
            sparkle_init_on_main_thread();
        });
    }
}

bool diri_os_updater_has_sparkle(void) {
    return g_sparkle_ready && (g_sparkle_controller != nil);
}

bool diri_os_updater_can_check(void) {
    if (!g_sparkle_ready || !g_sparkle_controller) return false;
    @autoreleasepool {
        SEL updater_sel = NSSelectorFromString(@"updater");
        if (![g_sparkle_controller respondsToSelector:updater_sel]) return false;
        typedef id (*ObjGetterFn)(id, SEL);
        id updater = ((ObjGetterFn)objc_msgSend)(g_sparkle_controller, updater_sel);
        if (!updater) return false;

        SEL can_sel = NSSelectorFromString(@"canCheckForUpdates");
        if (![updater respondsToSelector:can_sel]) return true;
        typedef BOOL (*BoolGetterFn)(id, SEL);
        return ((BoolGetterFn)objc_msgSend)(updater, can_sel) ? true : false;
    }
}

void diri_os_updater_check_for_updates(void) {
    if (!g_sparkle_ready || !g_sparkle_controller) return;
    dispatch_block_t invoke = ^{
        if (!g_sparkle_ready || !g_sparkle_controller) return;
        @autoreleasepool {
            SEL check_sel = NSSelectorFromString(@"checkForUpdates:");
            if ([g_sparkle_controller respondsToSelector:check_sel]) {
                typedef void (*CheckFn)(id, SEL, id);
                ((CheckFn)objc_msgSend)(g_sparkle_controller, check_sel, nil);
            }
        }
    };
    if ([NSThread isMainThread]) {
        invoke();
    } else {
        dispatch_async(dispatch_get_main_queue(), invoke);
    }
}

// Length of the staged update's version (0 when none is waiting). Cheap: read every frame.
int32_t diri_os_updater_staged(char *out_buf, int32_t cap) {
    if (!g_update_staged) return 0;
    if (!out_buf || cap <= 1) return 1;
    size_t n = strlen(g_update_version);
    if ((int32_t)n >= cap) n = (size_t)(cap - 1);
    memcpy(out_buf, g_update_version, n);
    out_buf[n] = '\0';
    return n > 0 ? (int32_t)n : 1;
}

// "Restart to update": Sparkle quits the app, installs, and reopens it.
void diri_os_updater_install_now(void) {
    if (!g_update_staged || !g_install_now) return;
    void (^block)(void) = g_install_now; // kept: Sparkle 2.3+ takes it again if the app didn't quit
    dispatch_async(dispatch_get_main_queue(), ^{ block(); });
}

// The app menu's "Restart to Update", for the note's own flow (update_ready.odin) to pick up.
static bool g_restart_asked = false;

bool diri_os_updater_take_restart(void) {
    bool asked = g_restart_asked;
    g_restart_asked = false;
    return asked;
}

void diri_os_updater_menu_restart(void) {
    g_restart_asked = true;
    diri_os_request_render();
}

void diri_os_announce(const char *text) {
    if (!text || !NSApp || ![[NSWorkspace sharedWorkspace] isVoiceOverEnabled]) return;
    NSString *s = [NSString stringWithUTF8String:text];
    if (s.length == 0) return;
    NSAccessibilityPostNotificationWithUserInfo(NSApp, NSAccessibilityAnnouncementRequestedNotification, @{
        NSAccessibilityAnnouncementKey : s,
        NSAccessibilityPriorityKey : @(NSAccessibilityPriorityMedium),
    });
}

int32_t diri_os_app_version(char *out_buf, int32_t cap) {
    @autoreleasepool {
        NSString *ver = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
        return copy_nsstring_utf8(ver, DIRI_APP_VERSION_FALLBACK, out_buf, cap);
    }
}

int32_t diri_os_app_build(char *out_buf, int32_t cap) {
    @autoreleasepool {
        NSString *build = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleVersion"];
        return copy_nsstring_utf8(build, DIRI_APP_BUILD_FALLBACK, out_buf, cap);
    }
}

// Human-facing version label for non-release builds: `DiriBuildLabel` written by
// build.sh ("dev <commit>"), or "dev" for a raw binary with no bundle version.
// Release bundles (scripts/build_release_appcast.sh) have neither, so this returns 0.
int32_t diri_os_app_build_label(char *out_buf, int32_t cap) {
    @autoreleasepool {
        NSBundle *b = [NSBundle mainBundle];
        NSString *label = [b objectForInfoDictionaryKey:@"DiriBuildLabel"];
        if (label && [label isKindOfClass:[NSString class]] && label.length > 0) {
            return copy_nsstring_utf8(label, "", out_buf, cap);
        }
        NSString *ver = [b objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
        if (!ver || ![ver isKindOfClass:[NSString class]] || ver.length == 0) {
            return copy_nsstring_utf8(nil, "dev", out_buf, cap);
        }
        if (out_buf && cap > 0) out_buf[0] = '\0';
        return 0;
    }
}

// Synchronous HTTPS appcast fetch via NSURLSession (call from a background thread
// via `diri_os_dispatch_async_bg` so the Metal UI loop stays 0ms-blocked!).
// Returns bytes written (>0) on success, or negative error code on failure:
//   -1 = invalid arguments or disallowed URL scheme
//   -2 = network error or timeout
//   -3 = non-2xx HTTP status
//   -4 = empty response body
int32_t diri_os_updater_fetch_appcast(const char *url, char *out_buf, int32_t cap) {
    if (!url || url[0] == '\0' || !out_buf || cap <= 1) return -1;
    out_buf[0] = '\0';

    @autoreleasepool {
        NSString *url_str = [NSString stringWithUTF8String:url];
        if (!url_str || url_str.length == 0) return -1;

        NSURL *ns_url = [NSURL URLWithString:url_str];
        if (!ns_url) return -1;

        NSString *scheme = [ns_url.scheme lowercaseString];
        NSString *host = [ns_url.host lowercaseString];
        bool allowed = [scheme isEqualToString:@"https"] ||
                       ([scheme isEqualToString:@"http"] &&
                        ([host isEqualToString:@"127.0.0.1"] || [host isEqualToString:@"localhost"]));
        if (!allowed) return -1;

        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.timeoutIntervalForRequest = 10.0;
        cfg.timeoutIntervalForResource = 15.0;
        cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        cfg.URLCache = nil;

        char ver_buf[64] = {0};
        diri_os_app_version(ver_buf, (int32_t)sizeof(ver_buf));
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:ns_url];
        req.HTTPMethod = @"GET";
        req.cachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        [req setValue:[NSString stringWithFormat:@"Diri/%s (macOS)", ver_buf] forHTTPHeaderField:@"User-Agent"];
        [req setValue:@"application/rss+xml, application/xml, text/xml;q=0.9" forHTTPHeaderField:@"Accept"];

        NSURLSession *session = [NSURLSession sessionWithConfiguration:cfg];
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);

        __block NSData *resp_data = nil;
        __block NSInteger status_code = 0;
        __block NSError *resp_err = nil;

        NSURLSessionDataTask *task = [session dataTaskWithRequest:req
                                                completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            resp_err = error;
            if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
                status_code = ((NSHTTPURLResponse *)response).statusCode;
            }
            resp_data = data;
            dispatch_semaphore_signal(sem);
        }];
        [task resume];

        dispatch_time_t deadline = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(16 * NSEC_PER_SEC));
        long timed_out = dispatch_semaphore_wait(sem, deadline);
        if (timed_out != 0) {
            [task cancel];
            [session invalidateAndCancel];
            return -2;
        }
        [session finishTasksAndInvalidate];

        if (resp_err != nil) return -2;
        if (status_code < 200 || status_code >= 300) return -3;
        if (!resp_data || resp_data.length == 0) return -4;

        size_t copy_len = (size_t)resp_data.length;
        if ((int32_t)copy_len >= cap) copy_len = (size_t)(cap - 1);
        memcpy(out_buf, resp_data.bytes, copy_len);
        out_buf[copy_len] = '\0';
        return (int32_t)copy_len;
    }
}
