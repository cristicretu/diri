// Native macOS WKWebView Browser preview host bridge for Diri 2.0.
// Pool of up to MAX_BROWSER_SESSIONS independent WKWebView instances sharing
// WKWebsiteDataStore.defaultDataStore (persistent localhost logins/cookies),
// Web Inspector / DevTools enabled, zero white flash in dark mode, and full
// support for single-tab + up to 4 side-by-side Dia split panes.

#import <Cocoa/Cocoa.h>
#import <WebKit/WebKit.h>
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#define MAX_BROWSER_SESSIONS 16

#ifndef DIRI_BROWSER_STATE_DEFINED
#define DIRI_BROWSER_STATE_DEFINED
typedef struct {
    char url[512];
    char title[160];
    bool can_go_back;
    bool can_go_forward;
    bool is_loading;
    float progress;
    char error_text[256];
} DiriBrowserState;
#endif

_Static_assert(sizeof(DiriBrowserState) == 936, "DiriBrowserState ABI layout mismatch");

// Implemented in platform_macos.m
extern NSView *diri_os_get_metal_view(void);
extern float diri_os_get_ui_zoom(void);
extern void diri_os_request_render(void);

// Forward declarations of public C ABI
int32_t diri_os_browser_create(const char *initial_url);
void diri_os_browser_destroy(int32_t slot);
void diri_os_browser_navigate(int32_t slot, const char *url);
void diri_os_browser_reload(int32_t slot);
void diri_os_browser_stop(int32_t slot);
void diri_os_browser_go_back(int32_t slot);
void diri_os_browser_go_forward(int32_t slot);
void diri_os_browser_set_frame(int32_t slot, float x, float y, float w, float h, bool visible);
void diri_os_browser_hide_all(void);
void diri_os_browser_hide_all_except(
    int32_t active_slot_a,
    int32_t active_slot_b,
    int32_t active_slot_c,
    int32_t active_slot_d
);
bool diri_os_browser_get_state(int32_t slot, DiriBrowserState *out_state);

static void *kDiriBrowserKVOContext = &kDiriBrowserKVOContext;

static void copy_nsstring_utf8(NSString *s, char *dst, size_t cap) {
    if (!dst || cap == 0) return;
    dst[0] = '\0';
    if (!s || s.length == 0) return;
    const char *utf8 = [s UTF8String];
    if (!utf8) return;
    size_t n = strlen(utf8);
    if (n >= cap) n = cap - 1;
    memcpy(dst, utf8, n);
    dst[n] = '\0';
}

static bool is_all_digits(NSString *s) {
    if (!s || s.length == 0 || s.length > 5) return false;
    for (NSUInteger i = 0; i < s.length; i++) {
        unichar c = [s characterAtIndex:i];
        if (c < '0' || c > '9') return false;
    }
    NSInteger port = [s integerValue];
    return port >= 1 && port <= 65535;
}

static NSString *normalize_browser_url_ns(const char *raw_cstr) {
    if (!raw_cstr || !raw_cstr[0]) {
        return @"http://localhost:3000";
    }
    NSString *raw = [NSString stringWithUTF8String:raw_cstr];
    if (!raw) return @"http://localhost:3000";
    NSString *s = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (s.length == 0) {
        return @"http://localhost:3000";
    }

    NSString *low = [s lowercaseString];
    if ([low hasPrefix:@"http://"] || [low hasPrefix:@"https://"] ||
        [low hasPrefix:@"file://"] || [low hasPrefix:@"about:"]) {
        return s;
    }

    // Bare port: "3000" or ":3000" -> "http://localhost:3000"
    if ([s hasPrefix:@":"] && is_all_digits([s substringFromIndex:1])) {
        return [NSString stringWithFormat:@"http://localhost%@", s];
    }
    if (is_all_digits(s)) {
        return [NSString stringWithFormat:@"http://localhost:%@", s];
    }

    // Localhost / loopback / .local / explicit host:port -> http://
    if ([low isEqualToString:@"localhost"] ||
        [low hasPrefix:@"localhost:"] ||
        [low hasPrefix:@"localhost/"] ||
        [low hasPrefix:@"127.0.0.1"] ||
        [low hasPrefix:@"0.0.0.0"] ||
        [low hasPrefix:@"[::1]"]) {
        return [NSString stringWithFormat:@"http://%@", s];
    }

    NSRange space_rng = [s rangeOfCharacterFromSet:[NSCharacterSet whitespaceCharacterSet]];
    if (space_rng.location == NSNotFound) {
        NSRange slash_rng = [s rangeOfString:@"/"];
        NSString *host_part = (slash_rng.location != NSNotFound) ? [s substringToIndex:slash_rng.location] : s;
        NSString *host_low = [host_part lowercaseString];
        if ([host_low hasSuffix:@".local"] || [host_low hasSuffix:@".localhost"] ||
            [host_low containsString:@".local:"] || [host_low containsString:@".localhost:"]) {
            return [NSString stringWithFormat:@"http://%@", s];
        }
        if ([host_part containsString:@":"]) {
            return [NSString stringWithFormat:@"http://%@", s];
        }
        if ([host_part containsString:@"."]) {
            return [NSString stringWithFormat:@"https://%@", s];
        }
    }

    // Fallback: encode as search query if spaces or bare word
    NSString *encoded = [s stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLQueryAllowedCharacterSet]];
    if (encoded.length > 0) {
        return [NSString stringWithFormat:@"https://www.google.com/search?q=%@", encoded];
    }
    return @"http://localhost:3000";
}

@class DiriBrowserDelegate;

typedef struct {
    bool active;
    bool observing;
    WKWebView *web_view;
    DiriBrowserDelegate *delegate;
    DiriBrowserState state;
    char requested_url[512];
} BrowserSlot;

static BrowserSlot g_browser_slots[MAX_BROWSER_SESSIONS];

static void browser_slot_sync_from_webview(int32_t slot) {
    if (slot < 0 || slot >= MAX_BROWSER_SESSIONS || !g_browser_slots[slot].active) return;
    BrowserSlot *bs = &g_browser_slots[slot];
    WKWebView *wv = bs->web_view;
    if (!wv) return;

    NSString *abs_url = wv.URL.absoluteString;
    if (abs_url && abs_url.length > 0) {
        copy_nsstring_utf8(abs_url, bs->state.url, sizeof(bs->state.url));
    } else if (bs->requested_url[0] != '\0') {
        strncpy(bs->state.url, bs->requested_url, sizeof(bs->state.url) - 1);
        bs->state.url[sizeof(bs->state.url) - 1] = '\0';
    }

    copy_nsstring_utf8(wv.title, bs->state.title, sizeof(bs->state.title));
    bs->state.can_go_back = wv.canGoBack ? true : false;
    bs->state.can_go_forward = wv.canGoForward ? true : false;
    bs->state.is_loading = wv.isLoading ? true : false;
    double prog = wv.estimatedProgress;
    if (prog < 0.0) prog = 0.0;
    if (prog > 1.0) prog = 1.0;
    bs->state.progress = (float)prog;
}

static void browser_slot_release_focus_if_needed(WKWebView *wv) {
    if (!wv) return;
    NSView *host = diri_os_get_metal_view();
    if (!host || !host.window) return;
    NSResponder *fr = host.window.firstResponder;
    if ([fr isKindOfClass:[NSView class]] && [(NSView *)fr isDescendantOf:wv]) {
        [host.window makeFirstResponder:host];
    }
}

static void browser_slot_attach_to_host(BrowserSlot *bs) {
    if (!bs || !bs->web_view) return;
    NSView *host = diri_os_get_metal_view();
    if (!host) return;
    if (bs->web_view.superview != host) {
        [bs->web_view removeFromSuperview];
        [host addSubview:bs->web_view];
    }
}

@interface DiriBrowserDelegate : NSObject <WKNavigationDelegate, WKUIDelegate>
@property (nonatomic, assign) int32_t slotIndex;
@end

@implementation DiriBrowserDelegate

- (void)observeValueForKeyPath:(NSString *)keyPath
                      ofObject:(id)object
                        change:(NSDictionary<NSKeyValueChangeKey, id> *)change
                       context:(void *)context {
    (void)keyPath;
    (void)object;
    (void)change;
    if (context != kDiriBrowserKVOContext) {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
        return;
    }
    browser_slot_sync_from_webview(self.slotIndex);
    diri_os_request_render();
}

- (void)webView:(WKWebView *)webView didStartProvisionalNavigation:(WKNavigation *)navigation {
    (void)webView;
    (void)navigation;
    int32_t s = self.slotIndex;
    if (s >= 0 && s < MAX_BROWSER_SESSIONS && g_browser_slots[s].active) {
        g_browser_slots[s].state.error_text[0] = '\0';
        browser_slot_sync_from_webview(s);
        g_browser_slots[s].state.is_loading = true;
        diri_os_request_render();
    }
}

- (void)webView:(WKWebView *)webView didCommitNavigation:(WKNavigation *)navigation {
    (void)webView;
    (void)navigation;
    int32_t s = self.slotIndex;
    if (s >= 0 && s < MAX_BROWSER_SESSIONS && g_browser_slots[s].active) {
        g_browser_slots[s].state.error_text[0] = '\0';
        browser_slot_sync_from_webview(s);
        diri_os_request_render();
    }
}

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {
    (void)webView;
    (void)navigation;
    int32_t s = self.slotIndex;
    if (s >= 0 && s < MAX_BROWSER_SESSIONS && g_browser_slots[s].active) {
        g_browser_slots[s].state.error_text[0] = '\0';
        browser_slot_sync_from_webview(s);
        g_browser_slots[s].state.is_loading = false;
        g_browser_slots[s].state.progress = 1.0f;
        diri_os_request_render();
    }
}

- (void)recordNavigationError:(NSError *)error {
    if (!error) return;
    // Ignore normal cancellations (e.g. rapid redirects or superseded loads)
    if ([error.domain isEqualToString:NSURLErrorDomain] && error.code == NSURLErrorCancelled) {
        return;
    }
    if ([error.domain isEqualToString:@"WebKitErrorDomain"] && error.code == 102) {
        return;
    }
    int32_t s = self.slotIndex;
    if (s >= 0 && s < MAX_BROWSER_SESSIONS && g_browser_slots[s].active) {
        copy_nsstring_utf8(error.localizedDescription,
                           g_browser_slots[s].state.error_text,
                           sizeof(g_browser_slots[s].state.error_text));
        browser_slot_sync_from_webview(s);
        g_browser_slots[s].state.is_loading = false;
        diri_os_request_render();
    }
}

- (void)webView:(WKWebView *)webView
    didFailProvisionalNavigation:(WKNavigation *)navigation
                       withError:(NSError *)error {
    (void)webView;
    (void)navigation;
    [self recordNavigationError:error];
}

- (void)webView:(WKWebView *)webView
    didFailNavigation:(WKNavigation *)navigation
            withError:(NSError *)error {
    (void)webView;
    (void)navigation;
    [self recordNavigationError:error];
}

- (void)webViewWebContentProcessDidTerminate:(WKWebView *)webView {
    (void)webView;
    int32_t s = self.slotIndex;
    if (s >= 0 && s < MAX_BROWSER_SESSIONS && g_browser_slots[s].active) {
        strncpy(g_browser_slots[s].state.error_text,
                "Web process terminated — reload to recover",
                sizeof(g_browser_slots[s].state.error_text) - 1);
        g_browser_slots[s].state.error_text[sizeof(g_browser_slots[s].state.error_text) - 1] = '\0';
        g_browser_slots[s].state.is_loading = false;
        diri_os_request_render();
    }
}

// Handle target="_blank" and window.open() by loading in the same tab instead of silently dropping!
- (WKWebView *)webView:(WKWebView *)webView
    createWebViewWithConfiguration:(WKWebViewConfiguration *)configuration
               forNavigationAction:(WKNavigationAction *)navigationAction
                    windowFeatures:(WKWindowFeatures *)windowFeatures {
    (void)configuration;
    (void)windowFeatures;
    if (!navigationAction.targetFrame || !navigationAction.targetFrame.isMainFrame) {
        if (navigationAction.request.URL) {
            [webView loadRequest:navigationAction.request];
        }
    }
    return nil;
}

- (void)webView:(WKWebView *)webView
    runJavaScriptAlertPanelWithMessage:(NSString *)message
                      initiatedByFrame:(WKFrameInfo *)frame
                     completionHandler:(void (^)(void))completionHandler {
    (void)webView;
    (void)frame;
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = message ?: @"";
    [alert addButtonWithTitle:@"OK"];
    [alert runModal];
    if (completionHandler) completionHandler();
}

- (void)webView:(WKWebView *)webView
    runJavaScriptConfirmPanelWithMessage:(NSString *)message
                        initiatedByFrame:(WKFrameInfo *)frame
                       completionHandler:(void (^)(BOOL result))completionHandler {
    (void)webView;
    (void)frame;
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = message ?: @"";
    [alert addButtonWithTitle:@"OK"];
    [alert addButtonWithTitle:@"Cancel"];
    NSModalResponse resp = [alert runModal];
    if (completionHandler) completionHandler(resp == NSAlertFirstButtonReturn);
}

@end

static NSArray<NSString *> *browser_kvo_keys(void) {
    return @[@"title", @"URL", @"loading", @"estimatedProgress", @"canGoBack", @"canGoForward"];
}

int32_t diri_os_browser_create(const char *initial_url) {
    @autoreleasepool {
        int32_t slot = -1;
        for (int32_t i = 0; i < MAX_BROWSER_SESSIONS; i++) {
            if (!g_browser_slots[i].active) {
                slot = i;
                break;
            }
        }
        if (slot < 0) return -1;

        WKWebViewConfiguration *cfg = [[WKWebViewConfiguration alloc] init];
        cfg.websiteDataStore = [WKWebsiteDataStore defaultDataStore];
        cfg.defaultWebpagePreferences.allowsContentJavaScript = YES;
        @try {
            [cfg.preferences setValue:@YES forKey:@"developerExtrasEnabled"];
        } @catch (NSException *ex) {
            (void)ex;
        }

        WKWebView *wv = [[WKWebView alloc] initWithFrame:NSMakeRect(0, 0, 100, 100) configuration:cfg];
        if (!wv) return -1;

        if (@available(macOS 13.3, *)) {
            wv.inspectable = YES;
        }
        // Dark-mode matching & transparent background while loading so zero white flash!
        @try {
            [wv setValue:@NO forKey:@"drawsBackground"];
        } @catch (NSException *ex) {
            (void)ex;
        }
        if (@available(macOS 12.0, *)) {
            wv.underPageBackgroundColor = [NSColor clearColor];
        }
        wv.allowsBackForwardNavigationGestures = YES;
        wv.allowsMagnification = YES;
        wv.hidden = YES;

        DiriBrowserDelegate *del = [[DiriBrowserDelegate alloc] init];
        del.slotIndex = slot;
        wv.navigationDelegate = del;
        wv.UIDelegate = del;

        BrowserSlot *bs = &g_browser_slots[slot];
        memset(&bs->state, 0, sizeof(bs->state));
        bs->requested_url[0] = '\0';
        bs->web_view = wv;
        bs->delegate = del;
        bs->active = true;

        for (NSString *key in browser_kvo_keys()) {
            [wv addObserver:del forKeyPath:key options:NSKeyValueObservingOptionNew context:kDiriBrowserKVOContext];
        }
        bs->observing = true;

        browser_slot_attach_to_host(bs);

        // Normalize and load initial URL immediately
        NSString *norm = normalize_browser_url_ns(initial_url);
        copy_nsstring_utf8(norm, bs->requested_url, sizeof(bs->requested_url));
        copy_nsstring_utf8(norm, bs->state.url, sizeof(bs->state.url));
        NSURL *u = [NSURL URLWithString:norm];
        if (u) {
            NSURLRequest *req = [NSURLRequest requestWithURL:u];
            [wv loadRequest:req];
            bs->state.is_loading = true;
        }

        diri_os_request_render();
        return slot;
    }
}

void diri_os_browser_destroy(int32_t slot) {
    if (slot < 0 || slot >= MAX_BROWSER_SESSIONS) return;
    @autoreleasepool {
        BrowserSlot *bs = &g_browser_slots[slot];
        if (!bs->active) return;

        WKWebView *wv = bs->web_view;
        DiriBrowserDelegate *del = bs->delegate;

        bs->active = false;
        if (wv) {
            browser_slot_release_focus_if_needed(wv);
            if (bs->observing && del) {
                for (NSString *key in browser_kvo_keys()) {
                    @try {
                        [wv removeObserver:del forKeyPath:key context:kDiriBrowserKVOContext];
                    } @catch (NSException *ex) {
                        (void)ex;
                    }
                }
            }
            wv.navigationDelegate = nil;
            wv.UIDelegate = nil;
            [wv stopLoading];
            [wv removeFromSuperview];
        }
        bs->observing = false;
        bs->web_view = nil;
        bs->delegate = nil;
        memset(&bs->state, 0, sizeof(bs->state));
        bs->requested_url[0] = '\0';
    }
}

void diri_os_browser_navigate(int32_t slot, const char *url) {
    if (slot < 0 || slot >= MAX_BROWSER_SESSIONS || !g_browser_slots[slot].active) return;
    @autoreleasepool {
        BrowserSlot *bs = &g_browser_slots[slot];
        WKWebView *wv = bs->web_view;
        if (!wv) return;

        NSString *norm = normalize_browser_url_ns(url);
        copy_nsstring_utf8(norm, bs->requested_url, sizeof(bs->requested_url));
        copy_nsstring_utf8(norm, bs->state.url, sizeof(bs->state.url));
        bs->state.error_text[0] = '\0';

        NSURL *u = [NSURL URLWithString:norm];
        if (!u) {
            strncpy(bs->state.error_text, "Invalid URL", sizeof(bs->state.error_text) - 1);
            bs->state.error_text[sizeof(bs->state.error_text) - 1] = '\0';
            diri_os_request_render();
            return;
        }
        [wv loadRequest:[NSURLRequest requestWithURL:u]];
        bs->state.is_loading = true;
        diri_os_request_render();
    }
}

void diri_os_browser_reload(int32_t slot) {
    if (slot < 0 || slot >= MAX_BROWSER_SESSIONS || !g_browser_slots[slot].active) return;
    @autoreleasepool {
        BrowserSlot *bs = &g_browser_slots[slot];
        WKWebView *wv = bs->web_view;
        if (!wv) return;
        bs->state.error_text[0] = '\0';
        if (wv.URL) {
            [wv reload];
        } else if (bs->requested_url[0] != '\0') {
            NSString *norm = normalize_browser_url_ns(bs->requested_url);
            NSURL *u = [NSURL URLWithString:norm];
            if (u) [wv loadRequest:[NSURLRequest requestWithURL:u]];
        }
        bs->state.is_loading = true;
        diri_os_request_render();
    }
}

void diri_os_browser_stop(int32_t slot) {
    if (slot < 0 || slot >= MAX_BROWSER_SESSIONS || !g_browser_slots[slot].active) return;
    @autoreleasepool {
        BrowserSlot *bs = &g_browser_slots[slot];
        if (bs->web_view) {
            [bs->web_view stopLoading];
            browser_slot_sync_from_webview(slot);
            bs->state.is_loading = false;
            diri_os_request_render();
        }
    }
}

void diri_os_browser_go_back(int32_t slot) {
    if (slot < 0 || slot >= MAX_BROWSER_SESSIONS || !g_browser_slots[slot].active) return;
    @autoreleasepool {
        BrowserSlot *bs = &g_browser_slots[slot];
        if (bs->web_view && bs->web_view.canGoBack) {
            bs->state.error_text[0] = '\0';
            [bs->web_view goBack];
        }
    }
}

void diri_os_browser_go_forward(int32_t slot) {
    if (slot < 0 || slot >= MAX_BROWSER_SESSIONS || !g_browser_slots[slot].active) return;
    @autoreleasepool {
        BrowserSlot *bs = &g_browser_slots[slot];
        if (bs->web_view && bs->web_view.canGoForward) {
            bs->state.error_text[0] = '\0';
            [bs->web_view goForward];
        }
    }
}

void diri_os_browser_hide_all_except(
    int32_t active_slot_a,
    int32_t active_slot_b,
    int32_t active_slot_c,
    int32_t active_slot_d
) {
    @autoreleasepool {
        for (int32_t i = 0; i < MAX_BROWSER_SESSIONS; i++) {
            BrowserSlot *bs = &g_browser_slots[i];
            if (!bs->active || !bs->web_view) continue;
            bool keep = (i == active_slot_a || i == active_slot_b ||
                         i == active_slot_c || i == active_slot_d);
            if (!keep && !bs->web_view.hidden) {
                browser_slot_release_focus_if_needed(bs->web_view);
                bs->web_view.hidden = YES;
            }
        }
    }
}

void diri_os_browser_hide_all(void) {
    diri_os_browser_hide_all_except(-1, -1, -1, -1);
}

void diri_os_browser_set_frame(int32_t slot, float x, float y, float w, float h, bool visible) {
    if (slot < 0) {
        diri_os_browser_hide_all();
        return;
    }
    if (slot >= MAX_BROWSER_SESSIONS || !g_browser_slots[slot].active) return;

    @autoreleasepool {
        BrowserSlot *bs = &g_browser_slots[slot];
        WKWebView *wv = bs->web_view;
        if (!wv) return;

        browser_slot_attach_to_host(bs);

        bool show = visible && isfinite(x) && isfinite(y) && isfinite(w) && isfinite(h) && w > 1.0f && h > 1.0f;
        if (!show) {
            if (!wv.hidden) {
                browser_slot_release_focus_if_needed(wv);
                wv.hidden = YES;
            }
            return;
        }

        float zoom = diri_os_get_ui_zoom();
        if (!isfinite(zoom) || zoom < 0.5f) zoom = 1.0f;

        // DiriMetalView.isFlipped == YES, so top-left logical coords * zoom map 1:1 to view points!
        CGFloat fx = floor((CGFloat)x * (CGFloat)zoom);
        CGFloat fy = floor((CGFloat)y * (CGFloat)zoom);
        CGFloat fw = ceil((CGFloat)w * (CGFloat)zoom);
        CGFloat fh = ceil((CGFloat)h * (CGFloat)zoom);
        NSRect target = NSMakeRect(fx, fy, fw, fh);

        NSRect cur = wv.frame;
        if (fabs(cur.origin.x - target.origin.x) > 0.25 ||
            fabs(cur.origin.y - target.origin.y) > 0.25 ||
            fabs(cur.size.width - target.size.width) > 0.25 ||
            fabs(cur.size.height - target.size.height) > 0.25) {
            [wv setFrame:target];
        }

        if (wv.hidden) {
            wv.hidden = NO;
        }
    }
}

bool diri_os_browser_get_state(int32_t slot, DiriBrowserState *out_state) {
    if (!out_state || slot < 0 || slot >= MAX_BROWSER_SESSIONS || !g_browser_slots[slot].active) {
        return false;
    }
    browser_slot_sync_from_webview(slot);
    *out_state = g_browser_slots[slot].state;
    return true;
}
